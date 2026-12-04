//
//  KeyboardDarkV2.m
//  功能：把系统键盘强制切换成深色（Dark），App 自身界面保持原有浅色不变。
//  注入：TrollStore / TrollFools 等把本 dylib 注入目标 App。
//
//  v2 相对 v1 的关键改动（v1 对微信无效的根本原因）：
//  v1 只对 UIResponder / UITextField / UITextView 「本类自己的实现」打补丁，
//  微信等 App 的自定义输入控件一旦自己实现了 becomeFirstResponder 或
//  setKeyboardAppearance:，就会完全绕过。
//  v2 改为运行时枚举 objc_getClassList() 里所有已加载类：
//   路 A  所有「UIResponder 子类且本类实现了 becomeFirstResponder」→ 前置强制深色
//   路 B  所有「本类实现了 setKeyboardAppearance:」的类 → 恒传 Dark(2)
//   路 C  自适应探测 UIKeyboard* / KeyboardStateManager 家族里名字含
//         Appearance / Dark 的私有 setter（存在才挂，不写死 selector）
//   路 D  键盘窗口（UITextEffectsWindow / UIKeyboardWindow）interfaceStyle 兜底
//   路 E  一次性自检：收集关键信息 + 弹窗/复制，用于判断是否真的被加载
//
//  全部 runtime 探测，方法/类缺失时安全跳过；只改键盘外观，不动 App 的
//  userInterfaceStyle，因此 App 界面仍是浅色。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <notify.h>
#include <CoreFoundation/CFPreferences.h>

#define KDLog(fmt, ...) NSLog((@"[KeyboardDarkOnly] " fmt), ##__VA_ARGS__)

// iOS 13 起 UIKeyboardAppearance：Default = 0, Light = 1, Dark = 2
static const NSInteger kKDDarkAppearance = 2;

static char KDInstallTrace[8192];
// 最近一次 Dock 视图树描述（供自检面板输出，用来定位工具条位置）
static NSString *KDLastDockTree = nil;
static NSString *KDLastDockReferenceName = nil;
// 启动调试卡片状态
static int KDInstalledCoreCount = 0;
static char KDLaunchCardKey;
static BOOL KDDiagnosticStarted = NO;
// 是否已成功接管 UIKBRenderConfig。
// 只有接管成功时才会去改 interfaceStyle，否则会出现
// 「键帽文字变白、背景仍浅色」的半深色状态。
static BOOL KDRenderConfigOverridden = NO;
// G1（configForAppearance:）是否已成功接管。
// 只有它生效时才配合改键盘窗口的 interfaceStyle，否则会回到「白字浅底」的半深色。
static BOOL KDConfigForAppearanceHooked = NO;
// 防止 lightConfig / darkConfig 相互调用造成递归
static __thread int KDRenderConfigDepth = 0;

#pragma mark - 开关

// 关闭方式：目标 App 的偏好设置里 KeyboardDarkOnlyDisabled = YES
static BOOL KDIsEnabled(void)
{
    static BOOL enabled = YES;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CFPropertyListRef global = CFPreferencesCopyAppValue(CFSTR("Enabled"), CFSTR("com.dylix.keyboarddark"));
        if (global != NULL) {
            if (CFGetTypeID(global) == CFBooleanGetTypeID()) {
                enabled = CFBooleanGetValue((CFBooleanRef)global);
            } else if (CFGetTypeID(global) == CFNumberGetTypeID()) {
                enabled = [(__bridge NSNumber *)global boolValue];
            }
            CFRelease(global);
            return;
        }
        id value = [[NSUserDefaults standardUserDefaults] objectForKey:@"KeyboardDarkOnlyDisabled"];
        if (value != nil && [value respondsToSelector:@selector(boolValue)] && [value boolValue]) {
            enabled = NO;
        }
    });
    return enabled;
}

// Dock 工具条单独开关（设置面板里的第二个开关，缺省开启）
static BOOL KDIsDockEnabled(void)
{
    CFPropertyListRef global = CFPreferencesCopyAppValue(CFSTR("DockEnabled"), CFSTR("com.dylix.keyboarddark"));
    if (global != NULL) {
        BOOL value = YES;
        if (CFGetTypeID(global) == CFBooleanGetTypeID()) {
            value = CFBooleanGetValue((CFBooleanRef)global);
        } else if (CFGetTypeID(global) == CFNumberGetTypeID()) {
            value = [(__bridge NSNumber *)global boolValue];
        }
        CFRelease(global);
        return value;
    }
    return YES;
}

#pragma mark - 记录

static void KDRecord(const char *format, ...)
{
    size_t used = strlen(KDInstallTrace);
    if (used >= sizeof(KDInstallTrace) - 2) {
        return;
    }
    va_list args;
    va_start(args, format);
    vsnprintf(KDInstallTrace + used, sizeof(KDInstallTrace) - used, format, args);
    va_end(args);
    size_t length = strlen(KDInstallTrace);
    if (length < sizeof(KDInstallTrace) - 1) {
        KDInstallTrace[length] = '\n';
        KDInstallTrace[length + 1] = '\0';
    }
}

#pragma mark - 强制深色（公开 API：UITextInputTraits）

static void KDForceDark(id object)
{
    if (object == nil || !KDIsEnabled()) {
        return;
    }
    SEL getAppearanceSel = @selector(keyboardAppearance);
    SEL setAppearanceSel = @selector(setKeyboardAppearance:);
    if (![object respondsToSelector:setAppearanceSel]) {
        return;
    }

    Class cls = object_getClass(object);
    Method getter = class_getInstanceMethod(cls, getAppearanceSel);
    if (getter != NULL) {
        NSInteger (*getAppearance)(id, SEL) = (NSInteger (*)(id, SEL))method_getImplementation(getter);
        if (getAppearance(object, getAppearanceSel) == kKDDarkAppearance) {
            return; // 已是深色，避免多余刷新
        }
    }

    Method setter = class_getInstanceMethod(cls, setAppearanceSel);
    if (setter == NULL) {
        return;
    }
    void (*setAppearance)(id, SEL, NSInteger) = (void (*)(id, SEL, NSInteger))method_getImplementation(setter);
    setAppearance(object, setAppearanceSel, kKDDarkAppearance);
}

#pragma mark - runtime 工具

// 只取「本类自己实现」的 Method，绝不修改父类实现。
static Method KDGetOwnMethod(Class cls, SEL sel)
{
    if (cls == Nil || sel == NULL) {
        return NULL;
    }
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    Method found = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == sel) {
            found = methods[i];
            break;
        }
    }
    if (methods != NULL) {
        free(methods);
    }
    return found;
}

// 判断 cls 是否为 ancestor 的子类（含自身）。
// 只用 class_getSuperclass，不触发目标类的 +initialize。
static BOOL KDIsSubclassOf(Class cls, Class ancestor)
{
    if (cls == Nil || ancestor == Nil) {
        return NO;
    }
    for (Class probe = cls; probe != Nil; probe = class_getSuperclass(probe)) {
        if (probe == ancestor) {
            return YES;
        }
    }
    return NO;
}

static BOOL KDMethodReturnsVoid(Method method)
{
    char type[16] = {0};
    method_getReturnType(method, type, sizeof(type));
    return type[0] == 'v';
}

static BOOL KDMethodReturnsBool(Method method)
{
    char type[16] = {0};
    method_getReturnType(method, type, sizeof(type));
    return type[0] == 'B' || type[0] == 'c';
}

static BOOL KDArgumentIsInteger(Method method, unsigned int index)
{
    char type[16] = {0};
    method_getArgumentType(method, index, type, sizeof(type));
    switch (type[0]) {
        case 'c': case 'C': case 'B':
        case 's': case 'S': case 'i': case 'I':
        case 'l': case 'L': case 'q': case 'Q':
            return YES;
        default:
            return NO;
    }
}

static Class *KDCopyClasses(int *outCount)
{
    int numClasses = objc_getClassList(NULL, 0);
    if (numClasses <= 0) {
        if (outCount) {
            *outCount = 0;
        }
        return NULL;
    }
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)numClasses);
    if (classes == NULL) {
        if (outCount) {
            *outCount = 0;
        }
        return NULL;
    }
    numClasses = objc_getClassList(classes, numClasses);
    if (outCount) {
        *outCount = numClasses;
    }
    return classes;
}

#pragma mark - 路 A：所有 UIResponder 子类的 becomeFirstResponder

static int KDInstallBecomeFirstResponderHooks(void)
{
    Class responderClass = NSClassFromString(@"UIResponder");
    if (responderClass == Nil) {
        return 0;
    }
    SEL sel = @selector(becomeFirstResponder);

    int numClasses = 0;
    Class *classes = KDCopyClasses(&numClasses);
    if (classes == NULL) {
        return 0;
    }

    int installed = 0;
    for (int i = 0; i < numClasses; i++) {
        @autoreleasepool {
            Class cls = classes[i];
            if (cls == Nil) {
                continue;
            }
            BOOL isResponder = NO;
            for (Class probe = cls; probe != Nil; probe = class_getSuperclass(probe)) {
                if (probe == responderClass) {
                    isResponder = YES;
                    break;
                }
            }
            if (!isResponder) {
                continue;
            }
            // 关键：这里绝不能用 class_getInstanceMethod 做预检查，
            // 它会触发目标类的 +initialize。启动阶段强行初始化宿主大量类
            // 会破坏其初始化顺序（实测导致微信闪退）。
            // KDGetOwnMethod 内部使用 class_copyMethodList，只读方法列表，安全。
            Method method = KDGetOwnMethod(cls, sel);
            if (method == NULL) {
                continue;
            }
            if (!KDMethodReturnsBool(method)) {
                continue;
            }
            IMP original = method_getImplementation(method);
            IMP replacement = imp_implementationWithBlock(^BOOL(id object, SEL command) {
                KDForceDark(object);
                return ((BOOL (*)(id, SEL))original)(object, command);
            });
            method_setImplementation(method, replacement);
            installed++;
            if (installed <= 60) {
                KDRecord("A: %s", class_getName(cls));
            }
        }
    }
    free(classes);
    return installed;
}

#pragma mark - 路 B：所有实现了 setKeyboardAppearance: 的类

static int KDInstallSetAppearanceHooks(void)
{
    SEL sel = @selector(setKeyboardAppearance:);
    Class viewClass = NSClassFromString(@"UIView");
    if (viewClass == Nil) {
        return 0;
    }

    int numClasses = 0;
    Class *classes = KDCopyClasses(&numClasses);
    if (classes == NULL) {
        return 0;
    }

    int installed = 0;
    for (int i = 0; i < numClasses; i++) {
        @autoreleasepool {
            Class cls = classes[i];
            if (cls == Nil) {
                continue;
            }
            // 只有视图类可能承载键盘外观；同时避免 class_getInstanceMethod（会触发 +initialize）
            if (!KDIsSubclassOf(cls, viewClass)) {
                continue;
            }
            Method method = KDGetOwnMethod(cls, sel);
            if (method == NULL) {
                continue;
            }
            if (!KDMethodReturnsVoid(method) || !KDArgumentIsInteger(method, 2)) {
                continue;
            }
            IMP original = method_getImplementation(method);
            IMP replacement = imp_implementationWithBlock(^(id object, NSInteger value) {
                NSInteger use = KDIsEnabled() ? kKDDarkAppearance : value;
                ((void (*)(id, SEL, NSInteger))original)(object, sel, use);
            });
            method_setImplementation(method, replacement);
            installed++;
            if (installed <= 60) {
                KDRecord("B: %s", class_getName(cls));
            }
        }
    }
    free(classes);
    return installed;
}

#pragma mark - 路 C：UIKeyboard* 家族里的私有 setter（自适应探测）

static BOOL KDIsKeyboardClass(const char *name)
{
    if (name == NULL) {
        return NO;
    }
    if (strncmp(name, "UIKeyboard", 10) == 0) {
        return YES;
    }
    if (strncmp(name, "_UIKeyboard", 11) == 0) {
        return YES;
    }
    if (strstr(name, "KeyboardStateManager") != NULL) {
        return YES;
    }
    return NO;
}

static int KDInstallKeyboardClassSetters(void)
{
    int numClasses = 0;
    Class *classes = KDCopyClasses(&numClasses);
    if (classes == NULL) {
        return 0;
    }

    int installed = 0;
    for (int i = 0; i < numClasses; i++) {
        @autoreleasepool {
            Class cls = classes[i];
            if (cls == Nil) {
                continue;
            }
            const char *className = class_getName(cls);
            if (!KDIsKeyboardClass(className)) {
                continue;
            }
            unsigned int count = 0;
            Method *methods = class_copyMethodList(cls, &count);
            if (methods == NULL) {
                continue;
            }
            for (unsigned int j = 0; j < count; j++) {
                Method method = methods[j];
                const char *selectorName = sel_getName(method_getName(method));
                if (strncmp(selectorName, "set", 3) != 0) {
                    continue;
                }
                BOOL hasAppearance = strstr(selectorName, "Appearance") != NULL;
                BOOL hasDark = strstr(selectorName, "Dark") != NULL;
                if (!hasAppearance && !hasDark) {
                    continue;
                }
                // 路 B 已覆盖 setKeyboardAppearance:，避免同一 Method 叠加两层
                if (strcmp(selectorName, "setKeyboardAppearance:") == 0) {
                    continue;
                }
                // 「自动跟随 App 外观」类开关交给路 G3 单独处理（强制 NO）。
                // 若在这里被当成外观 setter 传 2（=YES），反而会打开自动跟随，把键盘拉回浅色。
                if (strstr(selectorName, "AutomaticAppearance") != NULL) {
                    continue;
                }
                if (method_getNumberOfArguments(method) != 3) {
                    continue;
                }
                if (!KDMethodReturnsVoid(method) || !KDArgumentIsInteger(method, 2)) {
                    continue;
                }
                SEL sel = method_getName(method);
                BOOL darkSwitchStyle = (hasDark && !hasAppearance);
                IMP original = method_getImplementation(method);
                IMP replacement = imp_implementationWithBlock(^(id object, NSInteger value) {
                    NSInteger use = value;
                    if (KDIsEnabled()) {
                        use = darkSwitchStyle ? (NSInteger)1 : kKDDarkAppearance;
                    }
                    ((void (*)(id, SEL, NSInteger))original)(object, sel, use);
                });
                method_setImplementation(method, replacement);
                installed++;
                KDRecord("C: %s -%s", className, selectorName);
            }
            free(methods);
        }
    }
    free(classes);
    return installed;
}

#pragma mark - 路 E：接管 UIKBRenderConfig（键盘真正的着色层）

// 键盘的键帽背景/键帽图形由 UIKBRenderConfig 的 light / dark 两套配置决定。
// 只改 interfaceStyle 会让键帽文字变白、背景不变，所以这里把「请求浅色配置」
// 一律改成返回对应的深色配置。
static Class KDFindRenderConfigClass(void)
{
    // 不用 objc_getClassList 兜底（启动期全类 realize 会拖崩 Swift 宿主），
    // 只查已知类名。
    NSArray<NSString *> *candidates = @[@"UIKBRenderConfig", @"_UIKBRenderConfig"];
    for (NSString *name in candidates) {
        Class cls = NSClassFromString(name);
        if (cls != Nil) {
            return cls;
        }
    }
    return Nil;
}

static int KDInstallRenderConfigOverride(void)
{
    Class cls = KDFindRenderConfigClass();
    if (cls == Nil) {
        return 0;
    }
    Class metaClass = object_getClass(cls);
    unsigned int count = 0;
    Method *methods = class_copyMethodList(metaClass, &count);
    if (methods == NULL) {
        return 0;
    }

    typedef struct {
        char name[256];
        Method method;
    } KDClassMethodEntry;

    KDClassMethodEntry *entries = (KDClassMethodEntry *)calloc(count, sizeof(KDClassMethodEntry));
    if (entries == NULL) {
        free(methods);
        return 0;
    }

    unsigned int usable = 0;
    for (unsigned int i = 0; i < count; i++) {
        Method method = methods[i];
        if (method_getNumberOfArguments(method) != 2) {
            continue;
        }
        char returnType[16] = {0};
        method_getReturnType(method, returnType, sizeof(returnType));
        if (returnType[0] != '@') {
            continue;
        }
        const char *selectorName = sel_getName(method_getName(method));
        strlcpy(entries[usable].name, selectorName, sizeof(entries[usable].name));
        entries[usable].method = method;
        usable++;
    }

    int installed = 0;
    for (unsigned int i = 0; i < usable; i++) {
        NSString *lightName = [NSString stringWithUTF8String:entries[i].name];
        if (lightName == nil) {
            continue;
        }
        NSRange range = [lightName rangeOfString:@"light" options:NSCaseInsensitiveSearch];
        if (range.location == NSNotFound) {
            continue;
        }
        unichar firstCharacter = [lightName characterAtIndex:range.location];
        BOOL uppercase = (firstCharacter >= 'A' && firstCharacter <= 'Z');
        NSString *darkName = [lightName stringByReplacingCharactersInRange:range
                                                              withString:(uppercase ? @"Dark" : @"dark")];
        if (darkName == nil) {
            continue;
        }
        const char *darkCString = [darkName UTF8String];
        if (darkCString == NULL) {
            continue;
        }

        Method darkMethod = NULL;
        for (unsigned int j = 0; j < usable; j++) {
            if (strcmp(entries[j].name, darkCString) == 0) {
                darkMethod = entries[j].method;
                break;
            }
        }
        if (darkMethod == NULL) {
            continue; // 没有成对的深色方法，保守跳过
        }

        Method lightMethod = entries[i].method;
        SEL darkSelector = method_getName(darkMethod);
        IMP darkImplementation = method_getImplementation(darkMethod);
        IMP lightImplementation = method_getImplementation(lightMethod);
        IMP replacement = imp_implementationWithBlock(^id(id object, SEL command) {
            if (KDRenderConfigDepth > 2) {
                return ((id (*)(id, SEL))lightImplementation)(object, command);
            }
            KDRenderConfigDepth++;
            id result = ((id (*)(id, SEL))darkImplementation)(object, darkSelector);
            KDRenderConfigDepth--;
            return result;
        });
        method_setImplementation(lightMethod, replacement);
        installed++;
        KDRecord("E: %s -> %s", entries[i].name, darkCString);
    }

    free(entries);
    free(methods);
    if (installed > 0) {
        KDRenderConfigOverridden = YES;
    }
    return installed;
}

// 在 UIKBRenderConfig 上找一个「无参数、返回对象、名字含 dark」的类方法，
// 作为强制深色配置的提供者。
static IMP KDFindDarkConfigProvider(Class configClass, SEL *outSelector)
{
    if (configClass == Nil) {
        if (outSelector != NULL) {
            *outSelector = NULL;
        }
        return NULL;
    }
    Class metaClass = object_getClass(configClass);
    unsigned int count = 0;
    Method *methods = class_copyMethodList(metaClass, &count);
    if (methods == NULL) {
        if (outSelector != NULL) {
            *outSelector = NULL;
        }
        return NULL;
    }

    IMP best = NULL;
    SEL bestSelector = NULL;
    for (unsigned int i = 0; i < count; i++) {
        Method method = methods[i];
        if (method_getNumberOfArguments(method) != 2) {
            continue;
        }
        char returnType[16] = {0};
        method_getReturnType(method, returnType, sizeof(returnType));
        if (returnType[0] != '@') {
            continue;
        }
        const char *name = sel_getName(method_getName(method));
        if (strcasestr(name, "dark") == NULL) {
            continue;
        }
        if (strcmp(name, "darkConfig") == 0) {
            best = method_getImplementation(method);
            bestSelector = method_getName(method);
            break;
        }
        if (best == NULL) {
            best = method_getImplementation(method);
            bestSelector = method_getName(method);
        }
    }
    free(methods);
    if (outSelector != NULL) {
        *outSelector = bestSelector;
    }
    return best;
}

// 路 F：把键盘的 renderConfig 提供者直接换成深色配置。
// 只接受名字严格等于 renderConfig / _renderConfig 的无参对象 getter，避免误伤。
static int KDInstallRenderConfigProviderOverride(void)
{
    Class configClass = KDFindRenderConfigClass();
    if (configClass == Nil) {
        return 0;
    }
    SEL darkSelector = NULL;
    IMP darkImplementation = KDFindDarkConfigProvider(configClass, &darkSelector);
    if (darkImplementation == NULL || darkSelector == NULL) {
        return 0;
    }

    NSArray<NSString *> *classNames = @[
        @"UIKeyboardImpl", @"UIKeyboardStateManager",
        @"UIKeyboardLayout", @"UIKBKeyplaneView"
    ];
    int installed = 0;
    for (NSString *className in classNames) {
        Class cls = NSClassFromString(className);
        if (cls == Nil) {
            continue;
        }
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        if (methods == NULL) {
            continue;
        }
        for (unsigned int i = 0; i < count; i++) {
            Method method = methods[i];
            const char *selectorName = sel_getName(method_getName(method));
            if (strcmp(selectorName, "renderConfig") != 0 && strcmp(selectorName, "_renderConfig") != 0) {
                continue;
            }
            if (method_getNumberOfArguments(method) != 2) {
                continue;
            }
            char returnType[16] = {0};
            method_getReturnType(method, returnType, sizeof(returnType));
            if (returnType[0] != '@') {
                continue;
            }
            IMP original = method_getImplementation(method);
            Class providerClass = configClass;
            SEL providerSelector = darkSelector;
            IMP providerImplementation = darkImplementation;
            IMP replacement = imp_implementationWithBlock(^id(id object, SEL command) {
                id fallback = ((id (*)(id, SEL))original)(object, command);
                if (!KDIsEnabled()) {
                    return fallback;
                }
                id dark = ((id (*)(id, SEL))providerImplementation)(providerClass, providerSelector);
                return dark != nil ? dark : fallback;
            });
            method_setImplementation(method, replacement);
            installed++;
            KDRecord("F: %s -%s", class_getName(cls), selectorName);
        }
        free(methods);
    }
    return installed;
}

#pragma mark - 路 G：直接接管键盘外观决策（真正生效的一层）

// G1：+[UIKBRenderConfig configForAppearance:inputMode:traitEnvironment:]
// 这是键盘按「appearance + 输入法 + trait 环境」挑选渲染配置的真实入口，
// 把 appearance 强制成 Dark(2) 就能拿到完整的深色配置。
static int KDInstallConfigForAppearanceHook(void)
{
    Class configClass = KDFindRenderConfigClass();
    if (configClass == Nil) {
        return 0;
    }
    Class metaClass = object_getClass(configClass);
    SEL sel = NSSelectorFromString(@"configForAppearance:inputMode:traitEnvironment:");

    Method method = NULL;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(metaClass, &count);
    if (methods != NULL) {
        for (unsigned int i = 0; i < count; i++) {
            if (method_getName(methods[i]) == sel) {
                method = methods[i];
                break;
            }
        }
        free(methods);
    }
    if (method == NULL) {
        return 0;
    }
    if (method_getNumberOfArguments(method) != 5) {
        return 0;
    }
    if (!KDArgumentIsInteger(method, 2)) {
        return 0;
    }
    char type[16] = {0};
    method_getArgumentType(method, 3, type, sizeof(type));
    if (type[0] != '@') {
        return 0;
    }
    method_getArgumentType(method, 4, type, sizeof(type));
    if (type[0] != '@') {
        return 0;
    }

    IMP original = method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(^id(id object, NSInteger appearance, id inputMode, id traitEnvironment) {
        if (!KDIsEnabled()) {
            return ((id (*)(id, SEL, NSInteger, id, id))original)(object, sel, appearance, inputMode, traitEnvironment);
        }
        // 先按深色请求；若该输入法/环境下深色分支返回 nil，就回退到原始 appearance，
        // 保证键盘一定能构建出来：宁可浅色，也不能弹不出键盘。
        id result = ((id (*)(id, SEL, NSInteger, id, id))original)(object, sel, kKDDarkAppearance, inputMode, traitEnvironment);
        if (result == nil) {
            KDRecord("G1: dark 返回 nil，回退原 appearance=%ld", (long)appearance);
            result = ((id (*)(id, SEL, NSInteger, id, id))original)(object, sel, appearance, inputMode, traitEnvironment);
        }
        return result;
    });
    method_setImplementation(method, replacement);
    KDConfigForAppearanceHooked = YES;
    KDRecord("G1: configForAppearance: -> Dark");
    return 1;
}

// G2 / G3 已在 v8 移除：
//  - G2（setLayoutRenderConfig: 换通用 darkConfig）会让键盘布局拿到与 inputMode 不匹配的配置；
//  - G3（强制关闭 automatic appearance）会干扰 UIKeyboardSceneDelegate 的显示时序；
//  两者实测都导致键盘弹不出来。G1 已在真正的入口改写 appearance，不需要它们。

// G4：让 renderConfig 认为自己不是「浅色键盘」。
// Laetus 也引用 lightKeyboard，它直接决定键帽按浅色还是深色绘制。
static int KDInstallLightKeyboardOffHook(void)
{
    Class configClass = KDFindRenderConfigClass();
    if (configClass == Nil) {
        return 0;
    }
    SEL sel = @selector(lightKeyboard);
    Method method = KDGetOwnMethod(configClass, sel);
    if (method == NULL) {
        return 0;
    }
    char returnType[16] = {0};
    method_getReturnType(method, returnType, sizeof(returnType));
    if (returnType[0] != 'B' && returnType[0] != 'c') {
        return 0;
    }
    IMP original = method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(^BOOL(id object) {
        BOOL value = ((BOOL (*)(id, SEL))original)(object, sel);
        return KDIsEnabled() ? NO : value;
    });
    method_setImplementation(method, replacement);
    return 1;
}

// K2：UIKBKeyView 的着色入口（Laetus 的核心 hook 点）。
// 第一步把传入的 renderConfig 换成深色配置，第二步把键帽背景统一成同一个灰。
static int KDKeyViewColorHookCalls = 0;

static void KDUnifySingleKeycap(id keyView)
{
    if (![keyView isKindOfClass:[UIView class]]) {
        return;
    }
    UIView *view = (UIView *)keyView;
    UIColor *target = [UIColor colorWithRed:0.545 green:0.545 blue:0.545 alpha:1.0];
    view.backgroundColor = target;
    for (UIView *subview in view.subviews) {
        const char *name = class_getName([subview class]);
        if (name == NULL) {
            continue;
        }
        if (strstr(name, "Backdrop") != NULL || strstr(name, "Background") != NULL) {
            subview.backgroundColor = target;
        }
    }
}

static int KDInstallKeyViewColorHook(void)
{
    SEL sel = NSSelectorFromString(@"_updateColorsForRenderConfig:highlighted:");
    if (sel == NULL) {
        return 0;
    }
    Class configClass = KDFindRenderConfigClass();
    SEL darkSelector = NULL;
    IMP darkImplementation = NULL;
    if (configClass != Nil) {
        darkImplementation = KDFindDarkConfigProvider(configClass, &darkSelector);
    }

    // 不在启动阶段用 objc_getClassList 枚举全部类：iOS 16 上这会强制 realize 所有
    // Swift 类，宿主（尤其 SwiftUI App）会在自己的 +initialize/metadata 初始化里崩溃。
    // 这里只处理已知的键盘键帽类，够用且安全。
    NSArray<NSString *> *classNames = @[
        @"UIKBKeyView", @"UIKBKeyplaneView", @"UIKBBackgroundView",
        @"UIKBSplitKeyplaneView", @"UIKBHandwritingView", @"UIKBCandidateView",
        @"UIKBShapeView", @"UIKBInputView"
    ];
    int installed = 0;
    for (NSString *className in classNames) {
        @autoreleasepool {
            Class cls = NSClassFromString(className);
            if (cls == Nil) {
                continue;
            }
            const char *name = class_getName(cls);
            if (name == NULL) {
                continue;
            }
            Method method = KDGetOwnMethod(cls, sel);
            if (method == NULL) {
                continue;
            }
            if (method_getNumberOfArguments(method) != 4 || !KDMethodReturnsVoid(method)) {
                continue;
            }
            if (!KDArgumentIsInteger(method, 3)) {
                continue;
            }
            IMP original = method_getImplementation(method);
            IMP replacement = imp_implementationWithBlock(^(id object, id renderConfig, BOOL highlighted) {
                id use = renderConfig;
                if (KDIsEnabled() && darkImplementation != NULL && darkSelector != NULL) {
                    id dark = ((id (*)(id, SEL))darkImplementation)(configClass, darkSelector);
                    if (dark != nil) {
                        use = dark;
                    }
                }
                ((void (*)(id, SEL, id, BOOL))original)(object, sel, use, highlighted);
                if (KDIsEnabled()) {
                    KDKeyViewColorHookCalls++;
                    KDUnifySingleKeycap(object);
                }
            });
            method_setImplementation(method, replacement);
            installed++;
            KDRecord("K2: %s -_updateColorsForRenderConfig:highlighted:", name);
        }
    }
    return installed;
}

#pragma mark - 路 I：键面重建后补刷深色（修复偶发纯白按键）

// 键帽是画在 UIKBKeyView 的图层内容里的，颜色完全取决于当时的 renderConfig。
// 切换键盘页 / 第二套键盘 / 窗口 trait 被重置时，部分键会沿用缓存里的浅色配置，
// 表现为个别按键纯白。这里在键面布局后主动按深色配置重刷一次。
static void KDSweepKeyViewColors(UIView *rootView, id darkConfig, int depth)
{
    if (rootView == nil || depth > 12 || darkConfig == nil) {
        return;
    }
    const char *name = class_getName([rootView class]);
    if (name != NULL && strstr(name, "KeyView") != NULL) {
        SEL sel = NSSelectorFromString(@"_updateColorsForRenderConfig:highlighted:");
        Method method = class_getInstanceMethod(object_getClass(rootView), sel);
        if (method != NULL) {
            IMP imp = method_getImplementation(method);
            if (imp != NULL) {
                ((void (*)(id, SEL, id, BOOL))imp)(rootView, sel, darkConfig, NO);
            }
        }
    }
    for (UIView *subview in rootView.subviews) {
        KDSweepKeyViewColors(subview, darkConfig, depth + 1);
    }
}

static void KDSweepKeyplane(UIView *keyplane)
{
    if (keyplane == nil || !KDIsEnabled()) {
        return;
    }
    // 承载键盘的窗口 trait 也可能被重建，重新钉回深色
    if (@available(iOS 13.0, *)) {
        UIView *candidate = keyplane;
        while (candidate != nil && ![candidate isKindOfClass:[UIWindow class]]) {
            candidate = candidate.superview;
        }
        UIWindow *hostWindow = (UIWindow *)candidate;
        if (hostWindow != nil && hostWindow.overrideUserInterfaceStyle != UIUserInterfaceStyleDark) {
            hostWindow.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        }
    }

    Class configClass = KDFindRenderConfigClass();
    if (configClass == Nil) {
        return;
    }
    SEL darkSelector = NULL;
    IMP darkImplementation = KDFindDarkConfigProvider(configClass, &darkSelector);
    if (darkImplementation == NULL || darkSelector == NULL) {
        return;
    }
    id darkConfig = ((id (*)(id, SEL))darkImplementation)(configClass, darkSelector);
    if (darkConfig == nil) {
        return;
    }
    KDSweepKeyViewColors(keyplane, darkConfig, 0);
}

static IMP kOrig_KeyplaneLayoutSubviews = NULL;

static void KD_KeyplaneLayoutSubviews(id self, SEL _cmd)
{
    if (kOrig_KeyplaneLayoutSubviews != NULL) {
        ((void (*)(id, SEL))kOrig_KeyplaneLayoutSubviews)(self, _cmd);
    }
    if (!KDIsEnabled()) {
        return;
    }
    // 节流：布局期间频繁回调，150ms 内只补刷一次
    static CFAbsoluteTime lastSweep = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - lastSweep < 0.15) {
        return;
    }
    lastSweep = now;

    id plane = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        KDSweepKeyplane((UIView *)plane);
    });
}

static int KDInstallKeyplaneSweepHook(void)
{
    Class cls = NSClassFromString(@"UIKBKeyplaneView");
    if (cls == Nil) {
        return 0;
    }
    SEL sel = @selector(layoutSubviews);
    Method method = KDGetOwnMethod(cls, sel);
    if (method != NULL) {
        kOrig_KeyplaneLayoutSubviews = method_getImplementation(method);
        if (kOrig_KeyplaneLayoutSubviews == (IMP)KD_KeyplaneLayoutSubviews) {
            return 1;
        }
        method_setImplementation(method, (IMP)KD_KeyplaneLayoutSubviews);
        return 1;
    }
    Method inherited = class_getInstanceMethod(cls, sel);
    if (inherited == NULL) {
        return 0;
    }
    IMP original = method_getImplementation(inherited);
    const char *types = method_getTypeEncoding(inherited);
    if (types == NULL) {
        return 0;
    }
    if (!class_addMethod(cls, sel, (IMP)KD_KeyplaneLayoutSubviews, types)) {
        return 0;
    }
    kOrig_KeyplaneLayoutSubviews = original;
    return 1;
}

#pragma mark - 路 H：键盘 Dock 工具条（全选 / 复制 / 粘贴 / 历史 / 收起）

// 说明：本段是按功能重写，不是拷贝第三方插件的代码。
// 按钮列表、字体大小、历史按钮的通知名都可通过 NSUserDefaults 覆盖。
//   按钮列表：KeyboardDarkOnlyDockButtons = @[@{@"title":…, @"action":…}, …]
//   action 可选：selectAll / copy / paste / cut / undo / history / dismiss
//   字体：KeyboardDarkOnlyDockFontSize = 15
//   历史通知：KeyboardDarkOnlyHistoryNotification = com.squidforce.copyvault/show

static char KDDockToolbarKey;
static IMP kOrig_DockLayoutSubviews = NULL;

static NSArray<NSDictionary<NSString *, NSString *> *> *KDDockButtonConfigs(void)
{
    id stored = [[NSUserDefaults standardUserDefaults] objectForKey:@"KeyboardDarkOnlyDockButtons"];
    if ([stored isKindOfClass:[NSArray class]] && [(NSArray *)stored count] > 0) {
        NSMutableArray<NSDictionary<NSString *, NSString *> *> *result = [NSMutableArray array];
        for (id item in (NSArray *)stored) {
            if (![item isKindOfClass:[NSDictionary class]]) {
                continue;
            }
            id title = ((NSDictionary *)item)[@"title"];
            id action = ((NSDictionary *)item)[@"action"];
            if ([title isKindOfClass:[NSString class]] && [action isKindOfClass:[NSString class]]) {
                [result addObject:@{@"title": title, @"action": action}];
            }
        }
        if (result.count > 0) {
            return result;
        }
    }
    return @[
        @{@"title": @"全选", @"action": @"selectAll"},
        @{@"title": @"复制", @"action": @"copy"},
        @{@"title": @"粘贴", @"action": @"paste"},
        @{@"title": @"历史", @"action": @"history"},
        @{@"title": @"关键盘", @"action": @"dismiss"}
    ];
}

static NSString *KDConfiguredHistoryNotification(void)
{
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:@"KeyboardDarkOnlyHistoryNotification"];
    if ([value isKindOfClass:[NSString class]] && [(NSString *)value length] > 0) {
        return (NSString *)value;
    }
    return @"com.squidforce.copyvault/show";
}

static CGFloat KDDockFontSize(void)
{
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:@"KeyboardDarkOnlyDockFontSize"];
    if ([value respondsToSelector:@selector(doubleValue)]) {
        double size = [value doubleValue];
        if (size >= 9.0 && size <= 30.0) {
            return (CGFloat)size;
        }
    }
    return 15.0;
}

static void KDPerformDockAction(NSString *identifier)
{
    if (identifier.length == 0) {
        return;
    }
    UIApplication *application = [UIApplication sharedApplication];
    if ([identifier isEqualToString:@"selectAll"]) {
        [application sendAction:@selector(selectAll:) to:nil from:nil forEvent:nil];
    } else if ([identifier isEqualToString:@"copy"]) {
        [application sendAction:@selector(copy:) to:nil from:nil forEvent:nil];
    } else if ([identifier isEqualToString:@"paste"]) {
        [application sendAction:@selector(paste:) to:nil from:nil forEvent:nil];
    } else if ([identifier isEqualToString:@"cut"]) {
        [application sendAction:@selector(cut:) to:nil from:nil forEvent:nil];
    } else if ([identifier isEqualToString:@"undo"]) {
        [application sendAction:@selector(undo:) to:nil from:nil forEvent:nil];
    } else if ([identifier isEqualToString:@"clear"]) {
        [application sendAction:@selector(selectAll:) to:nil from:nil forEvent:nil];
        [application sendAction:@selector(delete:) to:nil from:nil forEvent:nil];
    } else if ([identifier isEqualToString:@"history"]) {
        NSString *notification = KDConfiguredHistoryNotification();
        if (notification.length > 0) {
            notify_post([notification UTF8String]);
        }
    } else if ([identifier isEqualToString:@"copyvault"]) {
        notify_post("com.squidforce.copyvault/show");
    } else if ([identifier isEqualToString:@"kayoko"]) {
        notify_post("codes.aurora.kayoko.core.show");
    } else if ([identifier isEqualToString:@"copylog"]) {
        notify_post("me.tomt000.copylog.showView");
    } else if ([identifier isEqualToString:@"dismiss"]) {
        [application sendAction:@selector(resignFirstResponder) to:nil from:nil forEvent:nil];
    }
}

static CGFloat KDDockToolbarHeight(void)
{
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:@"KeyboardDarkOnlyDockHeight"];
    if ([value respondsToSelector:@selector(doubleValue)]) {
        double height = [value doubleValue];
        if (height >= 28.0 && height <= 80.0) {
            return (CGFloat)height;
        }
    }
    return 44.0;
}

// 左侧要让出系统地球 / 表情按钮的宽度（默认 58pt，介于太近/太远之间，可通过 NSUserDefaults 调）
static CGFloat KDDockLeadingInset(void)
{
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:@"KeyboardDarkOnlyDockLeadingInset"];
    if ([value respondsToSelector:@selector(doubleValue)]) {
        double inset = [value doubleValue];
        if (inset >= 0.0 && inset <= 200.0) {
            return (CGFloat)inset;
        }
    }
    return 58.0;
}

// 未找到小地球时的底部安全距离，避免工具条落进 home 指示条留白
static CGFloat KDDockBottomInset(void)
{
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:@"KeyboardDarkOnlyDockBottomInset"];
    if ([value respondsToSelector:@selector(doubleValue)]) {
        double inset = [value doubleValue];
        if (inset >= 0.0 && inset <= 120.0) {
            return (CGFloat)inset;
        }
    }
    return 24.0;
}

// 找到系统 Dock 里的条目视图（小地球 / 表情等），用它作为对齐基准。
// 注意：小地球往往不在 dockView 的直接子视图里，必须递归查找。
static void KDCollectDockCandidates(UIView *view, NSMutableArray<UIView *> *out, NSUInteger depth)
{
    if (view == nil || depth > 8) {
        return;
    }
    const char *name = class_getName([view class]);
    if (name != NULL && (strstr(name, "DockItem") != NULL || strstr(name, "Globe") != NULL)) {
        [out addObject:view];
    }
    for (UIView *subview in view.subviews) {
        KDCollectDockCandidates(subview, out, depth + 1);
    }
}

static UIView *KDFindDockReferenceItem(UIView *dockView, UIView *exclude)
{
    NSMutableArray<UIView *> *candidates = [NSMutableArray array];
    KDCollectDockCandidates(dockView, candidates, 0);

    UIView *best = nil;
    for (UIView *candidate in candidates) {
        if (candidate == exclude || candidate.superview == nil) {
            continue;
        }
        // 取最左侧那个（就是小地球）
        if (best == nil || CGRectGetMinX(candidate.frame) < CGRectGetMinX(best.frame)) {
            best = candidate;
        }
    }
    return best;
}

// 把 Dock 视图树（类名 + frame）拍平成文本，供自检面板定位用
static NSString *KDDescribeViewTree(UIView *rootView, NSString *rootLabel)
{
    if (rootView == nil) {
        return @"(none)";
    }
    NSMutableString *text = [NSMutableString string];
    [text appendFormat:@"%@ %@ bounds=%@\n", rootLabel, NSStringFromClass([rootView class]),
        NSStringFromCGRect(rootView.bounds)];

    NSMutableArray<UIView *> *pending = [NSMutableArray arrayWithObject:rootView];
    NSUInteger cursor = 0;
    int printed = 0;
    while (cursor < pending.count && printed < 24) {
        UIView *view = pending[cursor];
        cursor++;
        for (UIView *subview in view.subviews) {
            [pending addObject:subview];
            CGRect frame = subview.frame;
            [text appendFormat:@"  %@ (%.0f,%.0f,%.0f,%.0f)\n",
                NSStringFromClass([subview class]),
                frame.origin.x, frame.origin.y, frame.size.width, frame.size.height];
            printed++;
            if (printed >= 24) {
                break;
            }
        }
    }
    if (pending.count > 25) {
        [text appendString:@"  ...\n"];
    }
    return text;
}

// 根据实测坐标手动摆位：小地球的 frame（例如 (2,310,80,68)）每一轮布局都可能变，
// 所以不用约束，直接按 frame 算：与其同一水平中线，左侧固定内缩，右侧留 8pt。
// 小地球图标往往不在那个 68pt 高按钮的正中（按钮底部要给 home 指示条留空间），
// 所以取按钮里 UIImageView 图标在 dockView 坐标系里的中线，而不是按钮中线。
static CGFloat KDReferenceIconCenterY(UIView *reference, UIView *dockView)
{
    if (reference == nil || dockView == nil) {
        return CGFLOAT_MAX;
    }
    UIView *icon = nil;
    for (UIView *subview in reference.subviews) {
        if ([subview isKindOfClass:[UIImageView class]]) {
            icon = subview;
            break;
        }
    }
    if (icon == nil) {
        return CGFLOAT_MAX;
    }
    CGRect iconRect = [icon convertRect:icon.bounds toView:dockView];
    if (iconRect.size.height < 4.0) {
        return CGFLOAT_MAX;
    }
    return CGRectGetMidY(iconRect);
}

// 长按小地球弹出的配置菜单所需的小工具
static UIView *KDLastDockView = nil;

static void KDEnsureDockToolbar(UIView *dockView);

static NSArray<NSString *> *KDActionIdentifiers(void)
{
    return @[@"selectAll", @"copy", @"paste", @"cut", @"undo", @"clear", @"history", @"dismiss",
             @"copyvault", @"kayoko", @"copylog"];
}

static NSString *KDActionTitle(NSString *actionID)
{
    static NSDictionary<NSString *, NSString *> *titles = nil;
    if (titles == nil) {
        titles = @{
            @"selectAll": @"全选",
            @"copy": @"复制",
            @"paste": @"粘贴",
            @"cut": @"剪切",
            @"undo": @"撤销",
            @"clear": @"清空",            @"history": @"历史",
            @"dismiss": @"关键盘",
            @"copyvault": @"CopyVault",
            @"kayoko": @"Kayoko",
            @"copylog": @"Copylog"
        };
    }
    NSString *title = titles[actionID];
    return title != nil ? title : actionID;
}

static void KDUpdateDockButtonAction(NSUInteger index, NSString *actionID)
{
    if (actionID.length == 0) {
        return;
    }
    NSMutableArray<NSMutableDictionary *> *configs = [NSMutableArray array];
    for (NSDictionary *config in KDDockButtonConfigs()) {
        [configs addObject:[config mutableCopy]];
    }
    if (index >= configs.count) {
        return;
    }
    configs[index][@"action"] = actionID;
    configs[index][@"title"] = KDActionTitle(actionID);
    [[NSUserDefaults standardUserDefaults] setObject:configs forKey:@"KeyboardDarkOnlyDockButtons"];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

static void KDUpdateDockFontSize(CGFloat size)
{
    [[NSUserDefaults standardUserDefaults] setObject:@(size) forKey:@"KeyboardDarkOnlyDockFontSize"];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

// 重建工具条（配置变更后调用），会连同小地球的菜单一起刷新
static void KDRefreshDockToolbar(UIView *dockView)
{
    if (dockView == nil) {
        return;
    }
    UIStackView *existing = objc_getAssociatedObject(dockView, &KDDockToolbarKey);
    if (existing != nil) {
        [existing removeFromSuperview];
        objc_setAssociatedObject(dockView, &KDDockToolbarKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    KDEnsureDockToolbar(dockView);
}

static void KDRefreshDockToolbars(void)
{
    KDRefreshDockToolbar(KDLastDockView);
}

static char KDSettingsPanelKey;
static char KDLongPressProxyKey;

static UIStackView *KDPanelStack(UIView *panel)
{
    for (UIView *subview in [panel.subviews copy]) {
        [subview removeFromSuperview];
    }
    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:panel.bounds];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    scroll.showsVerticalScrollIndicator = YES;
    [panel addSubview:scroll];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:panel.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor]
    ]];

    UIStackView *stack = [[UIStackView alloc] initWithFrame:CGRectZero];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentFill;
    stack.distribution = UIStackViewDistributionFill;
    stack.spacing = 0.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor]
    ]];
    return stack;
}

static void KDAddPanelRow(UIStackView *stack, NSString *title, BOOL checked, void (^handler)(void))
{
    UIButton *row = [UIButton buttonWithType:UIButtonTypeSystem];
    [row setTitle:title forState:UIControlStateNormal];
    row.titleLabel.font = [UIFont systemFontOfSize:14.0];
    [row setTitleColor:(checked ? [UIColor systemGreenColor] : [UIColor whiteColor])
              forState:UIControlStateNormal];
    row.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    row.backgroundColor = [UIColor clearColor];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    row.contentEdgeInsets = UIEdgeInsetsMake(0.0, 14.0, 0.0, 14.0);
#pragma clang diagnostic pop
    [row.heightAnchor constraintEqualToConstant:30.0].active = YES;
    [row addAction:[UIAction actionWithTitle:title image:nil identifier:nil handler:^(UIAction *uiAction) {
        if (handler != nil) {
            handler();
        }
    }] forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:row];

    UIView *separator = [[UIView alloc] initWithFrame:CGRectZero];
    separator.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.15];
    [separator.heightAnchor constraintEqualToConstant:0.5].active = YES;
    [stack addArrangedSubview:separator];
}

static void KDPanelShowRoot(UIView *panel, UIView *dockView);
static void KDPanelShowSlot(UIView *panel, UIView *dockView, NSInteger slot);

static void KDPanelShowRoot(UIView *panel, UIView *dockView)
{
    UIStackView *stack = KDPanelStack(panel);
    KDAddPanelRow(stack, @"工具条设置", NO, nil);
    NSArray<NSDictionary<NSString *, NSString *> *> *configs = KDDockButtonConfigs();
    for (NSUInteger index = 0; index < configs.count; index++) {
        NSString *current = configs[index][@"action"];
        NSString *title = [NSString stringWithFormat:@"› 设置按钮 %lu（%@）",
                           (unsigned long)(index + 1), KDActionTitle(current)];
        NSInteger slot = (NSInteger)index;
        KDAddPanelRow(stack, title, NO, ^{
            KDPanelShowSlot(panel, dockView, slot);
        });
    }
    KDAddPanelRow(stack, @"› 全局字号", NO, ^{
        KDPanelShowSlot(panel, dockView, -2);
    });
    KDAddPanelRow(stack, @"  恢复默认按钮", NO, ^{
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"KeyboardDarkOnlyDockButtons"];
        [[NSUserDefaults standardUserDefaults] synchronize];
        KDRefreshDockToolbar(dockView);
        KDPanelShowRoot(panel, dockView);
    });
    KDAddPanelRow(stack, @"  关闭", NO, ^{
        [panel removeFromSuperview];
    });
}

// 每个按钮自己的位置偏移（上下左右微调），不影响其它按钮
static CGPoint KDDockOffsetForSlot(NSUInteger slot)
{
    id stored = [[NSUserDefaults standardUserDefaults] objectForKey:@"KeyboardDarkOnlyDockOffsets"];
    if ([stored isKindOfClass:[NSDictionary class]]) {
        id value = ((NSDictionary *)stored)[[NSString stringWithFormat:@"%lu", (unsigned long)slot]];
        if ([value isKindOfClass:[NSArray class]] && [(NSArray *)value count] == 2) {
            NSArray *pair = (NSArray *)value;
            if ([pair[0] respondsToSelector:@selector(doubleValue)] &&
                [pair[1] respondsToSelector:@selector(doubleValue)]) {
                return CGPointMake([pair[0] doubleValue], [pair[1] doubleValue]);
            }
        }
    }
    return CGPointZero;
}

static void KDSetDockOffsetForSlot(NSUInteger slot, CGPoint offset)
{
    CGFloat dx = MAX(-80.0, MIN(80.0, offset.x));
    CGFloat dy = MAX(-80.0, MIN(80.0, offset.y));

    NSMutableDictionary *stored = [NSMutableDictionary dictionary];
    id existing = [[NSUserDefaults standardUserDefaults] objectForKey:@"KeyboardDarkOnlyDockOffsets"];
    if ([existing isKindOfClass:[NSDictionary class]]) {
        [stored addEntriesFromDictionary:existing];
    }

    NSString *key = [NSString stringWithFormat:@"%lu", (unsigned long)slot];
    if (fabs(dx) < 0.5 && fabs(dy) < 0.5) {
        [stored removeObjectForKey:key];
    } else {
        stored[key] = @[@(dx), @(dy)];
    }
    [[NSUserDefaults standardUserDefaults] setObject:stored forKey:@"KeyboardDarkOnlyDockOffsets"];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

static void KDPanelShowSlot(UIView *panel, UIView *dockView, NSInteger slot)
{
    UIStackView *stack = KDPanelStack(panel);
    KDAddPanelRow(stack, @"← 返回", NO, ^{
        KDPanelShowRoot(panel, dockView);
    });

    // 位置微调：单独平移这一个按钮，不影响其它按钮
    if (slot >= 0) {
        CGPoint offset = KDDockOffsetForSlot((NSUInteger)slot);
        KDAddPanelRow(stack, [NSString stringWithFormat:@"  当前偏移 x=%.0f y=%.0f", offset.x, offset.y], NO, nil);
        KDAddPanelRow(stack, @"  左移 4pt ←", NO, ^{
            KDSetDockOffsetForSlot((NSUInteger)slot, CGPointMake(offset.x - 4.0, offset.y));            KDRefreshDockToolbar(dockView);
            KDPanelShowSlot(panel, dockView, slot);
        });
        KDAddPanelRow(stack, @"  右移 4pt →", NO, ^{
            KDSetDockOffsetForSlot((NSUInteger)slot, CGPointMake(offset.x + 4.0, offset.y));
            KDRefreshDockToolbar(dockView);
            KDPanelShowSlot(panel, dockView, slot);
        });
        KDAddPanelRow(stack, @"  上移 4pt ↑", NO, ^{
            KDSetDockOffsetForSlot((NSUInteger)slot, CGPointMake(offset.x, offset.y - 4.0));
            KDRefreshDockToolbar(dockView);
            KDPanelShowSlot(panel, dockView, slot);
        });
        KDAddPanelRow(stack, @"  下移 4pt ↓", NO, ^{
            KDSetDockOffsetForSlot((NSUInteger)slot, CGPointMake(offset.x, offset.y + 4.0));
            KDRefreshDockToolbar(dockView);
            KDPanelShowSlot(panel, dockView, slot);
        });
        KDAddPanelRow(stack, @"  重置此按钮位置", NO, ^{
            KDSetDockOffsetForSlot((NSUInteger)slot, CGPointZero);
            KDRefreshDockToolbar(dockView);
            KDPanelShowSlot(panel, dockView, slot);
        });
    }

    if (slot == -2) {
        CGFloat currentSize = KDDockFontSize();
        for (NSNumber *size in @[@12, @13, @14, @15, @16, @18, @20]) {
            BOOL on = (fabs(currentSize - size.doubleValue) < 0.1);
            NSString *title = on ? [NSString stringWithFormat:@"✓ 字号 %@pt", size]
                                 : [NSString stringWithFormat:@"  字号 %@pt", size];
            KDAddPanelRow(stack, title, on, ^{
                KDUpdateDockFontSize((CGFloat)size.doubleValue);
                KDRefreshDockToolbar(dockView);
                KDPanelShowSlot(panel, dockView, -2);
            });
        }
        return;
    }

    NSArray<NSDictionary<NSString *, NSString *> *> *configs = KDDockButtonConfigs();
    if (slot < 0 || (NSUInteger)slot >= configs.count) {
        return;
    }
    NSString *current = configs[(NSUInteger)slot][@"action"];
    for (NSString *identifier in KDActionIdentifiers()) {
        BOOL on = [identifier isEqualToString:current];
        NSString *title = on ? [NSString stringWithFormat:@"✓ %@", KDActionTitle(identifier)]
                             : [NSString stringWithFormat:@"  %@", KDActionTitle(identifier)];
        KDAddPanelRow(stack, title, on, ^{
            KDUpdateDockButtonAction((NSUInteger)slot, identifier);
            KDRefreshDockToolbar(dockView);
            KDPanelShowSlot(panel, dockView, slot);
        });
    }
}

// 面板底色：默认取与键盘接近的中灰（0.37），可用 NSUserDefaults 覆盖
static CGFloat KDConfiguredPanelGray(void)
{
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:@"KeyboardDarkOnlyPanelGray"];
    if ([value respondsToSelector:@selector(doubleValue)]) {
        double gray = [value doubleValue];
        if (gray >= 0.0 && gray <= 1.0) {
            return (CGFloat)gray;
        }
    }
    return 0.37;
}

static void KDShowDockSettings(UIView *dockView)
{
    if (dockView == nil || !KDIsEnabled()) {
        return;
    }
    UIView *container = dockView;
    while (container.superview != nil) {
        container = container.superview;
    }
    if (container == nil) {
        return;
    }

    UIView *existing = objc_getAssociatedObject(container, &KDSettingsPanelKey);
    if (existing != nil) {
        [existing removeFromSuperview];
        objc_setAssociatedObject(container, &KDSettingsPanelKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }

    CGRect bounds = container.bounds;
    CGFloat width = MIN(272.0, bounds.size.width - 24.0);
    CGFloat maxHeight = bounds.size.height - 100.0;
    CGFloat x = 8.0;
    CGFloat y = (bounds.size.height - MIN(maxHeight, 280.0)) / 2.0;

    // 以工具条为锤点：面板贴着「全选」左侧、显示在工具条上方
    UIStackView *toolbar = objc_getAssociatedObject(dockView, &KDDockToolbarKey);
    if ([toolbar isKindOfClass:[UIView class]]) {
        CGRect toolbarRect = [toolbar convertRect:toolbar.bounds toView:container];
        if (toolbarRect.size.height > 8.0) {
            maxHeight = MAX(120.0, toolbarRect.origin.y - 16.0);
            x = toolbarRect.origin.x;
            if (x + width > bounds.size.width - 8.0) {
                x = bounds.size.width - 8.0 - width;
            }
            if (x < 8.0) {
                x = 8.0;
            }
            y = toolbarRect.origin.y - MIN(maxHeight, 280.0) - 8.0;
            if (y < 8.0) {
                y = 8.0;
            }
        }
    }

    CGFloat height = MIN(maxHeight, 280.0);
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(x, y, width, height)];
    panel.backgroundColor = [UIColor colorWithWhite:KDConfiguredPanelGray() alpha:0.98];
    panel.layer.cornerRadius = 12.0;
    panel.layer.borderWidth = 0.5;
    panel.layer.borderColor = [[UIColor colorWithWhite:1.0 alpha:0.16] CGColor];
    panel.layer.masksToBounds = YES;
    [container addSubview:panel];
    objc_setAssociatedObject(container, &KDSettingsPanelKey, panel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    KDPanelShowRoot(panel, dockView);
}

// 长按手势需要 target-action，所以用一个轻量代理对象转发
// 长按手势 target-action 的代理对象。用 objc_allocateClassPair 在运行时创建，
// 不在 __objc_classlist 里放类：arm64e 进程加载 PTR_64 镜像时，
// libobjc 处理类列表会崩（readClass 取到 PAC 高位指针）。
static char KDLongPressDockViewKey;

static void KDHandleLongPress(id self, SEL _cmd, UILongPressGestureRecognizer *gesture)
{
    if (gesture.state == UIGestureRecognizerStateBegan) {
        UIView *dockView = objc_getAssociatedObject(self, &KDLongPressDockViewKey);
        KDShowDockSettings(dockView);
    }
}

static Class KDLongPressProxyClass(void)
{
    static Class cls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cls = objc_allocateClassPair([NSObject class], "KDLongPressProxy", 0);
        if (cls != Nil) {
            class_addMethod(cls, @selector(handlePress:), (IMP)KDHandleLongPress, "v@:@");
            objc_registerClassPair(cls);
        }
    });
    return cls;
}

// 前向声明：KDAppWindows 定义在文件后部
static NSArray<UIWindow *> *KDAppWindows(void);

// 启动调试卡片：每个被注入的 App 启动时弹一次，直接告诉用户“进来了没”
static void KDShowLaunchCard(void)
{
    if (!KDIsEnabled() || ![NSThread isMainThread]) {
        return;
    }
    // 正式版默认不弹调试卡片；需要排查时写 KeyboardDarkOnlyShowLaunchCard = YES
    id showCard = [[NSUserDefaults standardUserDefaults] objectForKey:@"KeyboardDarkOnlyShowLaunchCard"];
    if (![showCard respondsToSelector:@selector(boolValue)] || ![showCard boolValue]) {
        return;
    }

    UIWindow *target = nil;
    for (UIWindow *window in KDAppWindows()) {
        if (window.isKeyWindow) {
            target = window;
            break;
        }
    }
    if (target == nil) {
        for (UIWindow *window in KDAppWindows()) {
            if (window.rootViewController != nil) {
                target = window;
                break;
            }
        }
    }
    if (target == nil || objc_getAssociatedObject(target, &KDLaunchCardKey) != nil) {
        return;
    }

    CGFloat width = MIN(330.0, target.bounds.size.width - 24.0);
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake((target.bounds.size.width - width) / 2.0, 70.0, width, 140.0)];
    card.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.97];
    card.layer.cornerRadius = 12.0;
    card.layer.masksToBounds = YES;
    card.layer.borderWidth = 0.5;
    card.layer.borderColor = [[UIColor colorWithWhite:1.0 alpha:0.18] CGColor];

    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(14.0, 12.0, width - 28.0, 78.0)];
    label.numberOfLines = 0;
    label.textColor = [UIColor whiteColor];
    label.font = [UIFont systemFontOfSize:12.5];
    label.text = [NSString stringWithFormat:
                  @"KeyboardDarkOnly v20 已加载\nbundle: %@\ncore hook: %d 项\nG1(configForAppearance): %@   K2(键帽)调用: %d",
                  [[NSBundle mainBundle] bundleIdentifier],
                  KDInstalledCoreCount,
                  KDConfigForAppearanceHooked ? @"YES" : @"NO",
                  KDKeyViewColorHookCalls];
    [card addSubview:label];

    UIButton *settings = [UIButton buttonWithType:UIButtonTypeSystem];
    settings.frame = CGRectMake(12.0, 98.0, 100.0, 32.0);
    [settings setTitle:@"设置面板" forState:UIControlStateNormal];    settings.titleLabel.font = [UIFont systemFontOfSize:13.0];
    [settings addAction:[UIAction actionWithTitle:@"设置面板" image:nil identifier:nil handler:^(UIAction *action) {
        if (KDLastDockView != nil) {
            KDShowDockSettings(KDLastDockView);
        } else {
            label.text = @"键盘还没出现过：请先点开任意输入框，再长按工具条按钮进入设置";
        }
    }] forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:settings];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(width - 92.0, 98.0, 80.0, 32.0);
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:13.0];
    [close addAction:[UIAction actionWithTitle:@"关闭" image:nil identifier:nil handler:^(UIAction *action) {
        [card removeFromSuperview];
    }] forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:close];

    [target addSubview:card];
    objc_setAssociatedObject(target, &KDLaunchCardKey, card, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       [card removeFromSuperview];
                   });
}

// 长按小地球弹出的菜单：每个按钮一个子菜单 + 全局字号 + 恢复默认
static UIMenu *KDGlobeMenu(void)
{
    NSArray<NSDictionary<NSString *, NSString *> *> *configs = KDDockButtonConfigs();
    NSMutableArray<UIMenu *> *submenus = [NSMutableArray array];

    for (NSUInteger index = 0; index < configs.count; index++) {
        NSString *current = configs[index][@"action"];
        NSMutableArray<UIAction *> *children = [NSMutableArray array];
        for (NSString *identifier in KDActionIdentifiers()) {
            UIAction *action = [UIAction actionWithTitle:KDActionTitle(identifier)
                                                   image:nil
                                              identifier:nil
                                                 handler:^(UIAction *selected) {
                KDUpdateDockButtonAction(index, identifier);
                KDRefreshDockToolbars();
            }];
            action.state = [identifier isEqualToString:current] ? UIMenuElementStateOn : UIMenuElementStateOff;
            [children addObject:action];
        }
        NSString *title = [NSString stringWithFormat:@"设置按钮 %lu（%@）",
                           (unsigned long)(index + 1), KDActionTitle(current)];
        [submenus addObject:[UIMenu menuWithTitle:title children:children]];
    }

    NSMutableArray<UIAction *> *sizes = [NSMutableArray array];
    CGFloat currentSize = KDDockFontSize();
    for (NSNumber *size in @[@12, @13, @14, @15, @16, @18, @20]) {
        UIAction *action = [UIAction actionWithTitle:[NSString stringWithFormat:@"%@pt", size]
                                               image:nil
                                          identifier:nil
                                             handler:^(UIAction *selected) {
            KDUpdateDockFontSize((CGFloat)size.doubleValue);
            KDRefreshDockToolbars();
        }];
        action.state = (fabs(currentSize - size.doubleValue) < 0.1) ? UIMenuElementStateOn : UIMenuElementStateOff;
        [sizes addObject:action];
    }
    [submenus addObject:[UIMenu menuWithTitle:@"全局字号" children:sizes]];

    UIAction *reset = [UIAction actionWithTitle:@"恢复默认按钮"
                                          image:nil
                                     identifier:nil
                                        handler:^(UIAction *selected) {
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"KeyboardDarkOnlyDockButtons"];
        [[NSUserDefaults standardUserDefaults] synchronize];
        KDRefreshDockToolbars();
    }];
    [submenus addObject:[UIMenu menuWithTitle:@"工具条" children:@[reset]]];

    return [UIMenu menuWithTitle:@"键盘工具条设置" children:submenus];
}

// 取小地球图标在 dock 坐标系里的右缘，用来保证工具条不会压到地球上
static CGFloat KDReferenceMaxX(UIView *reference, UIView *dockView)
{
    if (reference == nil || dockView == nil) {
        return -CGFLOAT_MAX;
    }
    CGRect rect = [reference convertRect:reference.bounds toView:dockView];
    for (UIView *subview in reference.subviews) {
        if ([subview isKindOfClass:[UIImageView class]]) {
            CGRect iconRect = [subview convertRect:subview.bounds toView:dockView];
            if (iconRect.size.width >= 4.0) {
                rect = iconRect;
            }
            break;
        }
    }
    return CGRectGetMaxX(rect);
}

static void KDApplyDockToolbarFrame(UIView *dockView, UIStackView *stack, UIView *reference)
{
    if (dockView == nil || stack == nil) {
        return;
    }
    CGRect bounds = dockView.bounds;
    CGFloat height = KDDockToolbarHeight();
    CGFloat leading = KDDockLeadingInset();
    CGFloat trailing = 8.0;
    CGFloat y = bounds.size.height - KDDockBottomInset() - height;
    if (reference != nil) {
        // 优先对齐图标中线；取不到图标时退回按钮中线
        CGFloat iconCenterY = KDReferenceIconCenterY(reference, dockView);
        CGFloat centerY = (iconCenterY != CGFLOAT_MAX) ? iconCenterY : CGRectGetMidY(reference.frame);
        y = centerY - height / 2.0;
    }
    // 关键：左边缘不能写死。不同输入法（拼音 / QWERTY）里小地球位置不同，
    // 固定值会让第一个按钮被压到地球下面，所以取「配置值」与「地球图标右缘 + 6」的较大者。
    CGFloat minLeading = KDDockLeadingInset();
    if (reference != nil) {
        CGFloat iconMaxX = KDReferenceMaxX(reference, dockView);
        if (iconMaxX != -CGFLOAT_MAX && iconMaxX + 6.0 > minLeading) {
            minLeading = iconMaxX + 6.0;
        }
    }
    if (leading < minLeading) {
        leading = minLeading;
    }

    CGFloat width = bounds.size.width - leading - trailing;
    // 剩余宽度太窄时，宁可减少右侧留白也不回头压地球
    if (width < 160.0) {
        width = bounds.size.width - leading - 4.0;
    }
    if (width < 80.0) {
        width = 80.0;
    }
    if (y < 0.0) {
        y = 0.0;
    }
    stack.translatesAutoresizingMaskIntoConstraints = YES;
    stack.autoresizingMask = UIViewAutoresizingNone;
    stack.frame = CGRectMake(leading, y, width, height);
}

static void KDEnsureDockToolbar(UIView *dockView)
{
    if (dockView == nil || !KDIsEnabled() || !KDIsDockEnabled()) {
        return;
    }
    UIStackView *existing = objc_getAssociatedObject(dockView, &KDDockToolbarKey);
    KDLastDockView = dockView;
    if (existing != nil) {
        // 每一轮布局都按小地球的真实坐标重新摆位，保证始终同一水平线
        UIView *reference = KDFindDockReferenceItem(dockView, existing);
        KDApplyDockToolbarFrame(dockView, existing, reference);
        return;
    }

    NSArray<NSDictionary<NSString *, NSString *> *> *configs = KDDockButtonConfigs();
    if (configs.count == 0) {
        return;
    }

    UIStackView *stack = [[UIStackView alloc] initWithFrame:CGRectZero];
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.distribution = UIStackViewDistributionFillEqually;
    stack.alignment = UIStackViewAlignmentFill;
    stack.spacing = 0.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    CGFloat fontSize = KDDockFontSize();
    for (NSUInteger slotIndex = 0; slotIndex < configs.count; slotIndex++) {
        NSDictionary<NSString *, NSString *> *config = configs[slotIndex];
        NSString *title = config[@"title"];
        NSString *action = config[@"action"];
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        [button setTitle:title forState:UIControlStateNormal];
        button.titleLabel.font = [UIFont systemFontOfSize:fontSize weight:UIFontWeightRegular];
        button.titleLabel.adjustsFontSizeToFitWidth = YES;
        button.titleLabel.minimumScaleFactor = 0.7;
        [button setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
        [button addAction:[UIAction actionWithTitle:title image:nil identifier:nil handler:^(UIAction *uiAction) {
            KDPerformDockAction(action);
        }] forControlEvents:UIControlEventTouchUpInside];
        // 长按工具条任一按钮打开设置面板；单击仍执行该按钮自身功能
        id proxy = [[KDLongPressProxyClass() alloc] init];
        objc_setAssociatedObject(proxy, &KDLongPressDockViewKey, dockView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UILongPressGestureRecognizer *press =
            [[UILongPressGestureRecognizer alloc] initWithTarget:proxy action:@selector(handlePress:)];
        press.minimumPressDuration = 0.45;
        press.cancelsTouchesInView = NO;
        [button addGestureRecognizer:press];
        objc_setAssociatedObject(button, &KDLongPressProxyKey, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        // 应用该按钮自己的位置偏移（只平移它自己）
        CGPoint buttonOffset = KDDockOffsetForSlot(slotIndex);
        if (fabs(buttonOffset.x) > 0.1 || fabs(buttonOffset.y) > 0.1) {
            button.transform = CGAffineTransformMakeTranslation(buttonOffset.x, buttonOffset.y);
        }
        [stack addArrangedSubview:button];    }

    [dockView addSubview:stack];
    UIView *reference = KDFindDockReferenceItem(dockView, stack);
    KDApplyDockToolbarFrame(dockView, stack, reference);

    objc_setAssociatedObject(dockView, &KDDockToolbarKey, stack, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    KDRecord("H: dock 工具条已插入 %lu 个按钮 (reference=%s)", (unsigned long)configs.count,
             reference != NULL ? class_getName([reference class]) : "none");
    KDLastDockTree = KDDescribeViewTree(dockView, @"dock");
    KDLastDockReferenceName = reference != NULL ? NSStringFromClass([reference class]) : @"(none)";
}

static void KD_DockLayoutSubviews(id self, SEL _cmd)
{
    if (kOrig_DockLayoutSubviews != NULL) {
        ((void (*)(id, SEL))kOrig_DockLayoutSubviews)(self, _cmd);
    }
    if (KDIsEnabled()) {
        KDEnsureDockToolbar((UIView *)self);
    }
}

static int KDInstallDockToolbarHook(void)
{
    Class cls = NSClassFromString(@"UIKeyboardDockView");
    if (cls == Nil) {
        return 0;
    }
    SEL sel = @selector(layoutSubviews);
    Method method = KDGetOwnMethod(cls, sel);
    if (method == NULL) {
        // Dock 类可能继承 layoutSubviews；仅在这里查询父类实现，并在 Dock 子类新增方法，
        // 避免修改 UIView 的共享实现。
        method = class_getInstanceMethod(cls, sel);
        if (method == NULL) {
            return 0;
        }
        IMP original = method_getImplementation(method);
        const char *types = method_getTypeEncoding(method);
        if (types == NULL) {
            return 0;
        }
        if (!class_addMethod(cls, sel, (IMP)KD_DockLayoutSubviews, types)) {
            return 0;
        }
        kOrig_DockLayoutSubviews = original;
    } else {
        kOrig_DockLayoutSubviews = method_getImplementation(method);
        if (kOrig_DockLayoutSubviews == (IMP)KD_DockLayoutSubviews) {
            return 1;
        }
        method_setImplementation(method, (IMP)KD_DockLayoutSubviews);
    }
    if (kOrig_DockLayoutSubviews == NULL) {
        return 0;
    }
    return 1;
}

#pragma mark - 路 D：键盘窗口 interfaceStyle 兜底

static NSArray<UIWindow *> *KDAllWindows(void)
{
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [[UIApplication sharedApplication] connectedScenes]) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                UIWindowScene *windowScene = (UIWindowScene *)scene;
                [windows addObjectsFromArray:windowScene.windows];
            }
        }
    }
    // 有些 App 自己管理 window（不进 scene.windows），无条件合并一次更可靠
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    for (UIWindow *window in [[UIApplication sharedApplication] windows]) {
        if (![windows containsObject:window]) {
            [windows addObject:window];
        }
    }
#pragma clang diagnostic pop
    return windows;
}

// 只取 App 自己的窗口，排除键盘/文本特效窗口，
// 否则诊断面板会被贴到键盘所在窗口里而看不到。
static NSArray<UIWindow *> *KDAppWindows(void)
{
    NSMutableArray<UIWindow *> *result = [NSMutableArray array];
    for (UIWindow *window in KDAllWindows()) {
        const char *name = class_getName([window class]);
        if (name == NULL) {
            continue;
        }
        if (strstr(name, "TextEffects") != NULL || strstr(name, "Keyboard") != NULL) {
            continue;
        }
        [result addObject:window];
    }
    if (result.count == 0) {
        [result addObjectsFromArray:KDAllWindows()];
    }
    return result;
}

// 加载 / 安装状态的醒目提示：不依赖键盘，也不依赖 present，
// 直接贴在窗口最上层，确保一定能看到。
static void KDShowBanner(NSString *text)
{
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            KDShowBanner(text);
        });
        return;
    }
    UIWindow *target = nil;
    for (UIWindow *window in KDAppWindows()) {
        if (window.isKeyWindow) {
            target = window;
            break;
        }
    }
    if (target == nil) {
        for (UIWindow *window in KDAppWindows()) {
            if (window.rootViewController != nil) {
                target = window;
                break;
            }
        }
    }
    if (target == nil) {
        KDLog(@"没有可用窗口，横幅无法显示");
        return;
    }
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(0.0, 60.0, target.bounds.size.width, 40.0)];
    label.numberOfLines = 0;
    label.backgroundColor = [UIColor colorWithRed:0.75 green:0.0 blue:0.0 alpha:0.92];
    label.textColor = [UIColor whiteColor];
    label.font = [UIFont systemFontOfSize:12.0];
    label.textAlignment = NSTextAlignmentCenter;
    label.text = text;
    [label sizeToFit];
    CGRect frame = label.frame;
    frame.origin.x = 0.0;
    frame.origin.y = 60.0;
    frame.size.width = target.bounds.size.width;
    label.frame = frame;
    [target addSubview:label];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       [label removeFromSuperview];
                   });
}

static void KDApplyDarkToKeyboardWindows(void)
{
    // 必须与 G1 配合：G1 负责 renderConfig（文字/键帽配色），
    // 这里负责键盘窗口的 interfaceStyle（键帽模糊材质、键盘底板）。
    // 只改其中一层都会得到半深色：只改 trait → 白字浅底；只改 renderConfig → 键帽仍是浅灰尘。
    if (!KDIsEnabled() || !KDConfigForAppearanceHooked || ![NSThread isMainThread]) {
        return;
    }
    if (@available(iOS 13.0, *)) {
        for (UIWindow *window in KDAllWindows()) {
            const char *name = class_getName([window class]);
            if (name == NULL) {
                continue;
            }
            if (strstr(name, "TextEffects") == NULL && strstr(name, "KeyboardWindow") == NULL) {
                continue;
            }
            if (window.overrideUserInterfaceStyle != UIUserInterfaceStyleDark) {
                window.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
            }
        }
    }
}

#pragma mark - 路 E：一次性自检

#pragma mark - 键帽颜色统一（v12）

// 键盘真正的视图树不在我们能枚举到的窗口里，
// 因此从 UIKeyboardLayoutStar（键盘布局视图）实例出发往下找键帽。
static id KDLastKeyboardLayoutView = nil;

static int KDInstallLayoutCaptureHook(void)
{
    Class cls = NSClassFromString(@"UIKeyboardLayoutStar");
    if (cls == Nil) {
        return 0;
    }
    int installed = 0;

    SEL appearanceSel = @selector(setKeyboardAppearance:);
    Method appearanceMethod = KDGetOwnMethod(cls, appearanceSel);
    if (appearanceMethod != NULL) {
        IMP original = method_getImplementation(appearanceMethod);
        IMP replacement = imp_implementationWithBlock(^(id object, NSInteger appearance) {            if (KDLastKeyboardLayoutView != object) {
                KDLastKeyboardLayoutView = object;
            }
            ((void (*)(id, SEL, NSInteger))original)(object, appearanceSel, appearance);
        });
        method_setImplementation(appearanceMethod, replacement);
        installed++;
    }

    SEL moveSel = @selector(didMoveToWindow);
    Method moveMethod = KDGetOwnMethod(cls, moveSel);
    if (moveMethod != NULL) {
        IMP original = method_getImplementation(moveMethod);
        IMP replacement = imp_implementationWithBlock(^(id object) {
            if (KDLastKeyboardLayoutView != object) {
                KDLastKeyboardLayoutView = object;
            }
            ((void (*)(id, SEL))original)(object, moveSel);
        });
        method_setImplementation(moveMethod, replacement);
        installed++;
    }
    return installed;
}

// 自检用：列出布局视图的两层子视图类名
static NSString *KDSubviewsReport(UIView *view)
{
    if (view == nil) {
        return @"(none)";
    }
    NSMutableString *text = [NSMutableString stringWithFormat:@"%@[", NSStringFromClass([view class])];
    int direct = 0;
    for (UIView *subview in view.subviews) {
        if (direct++ >= 12) {
            [text appendString:@"..."];
            break;
        }
        [text appendFormat:@"%@(", NSStringFromClass([subview class])];
        int nested = 0;
        for (UIView *second in subview.subviews) {
            if (nested++ >= 6) {
                [text appendString:@"..."];
                break;
            }
            [text appendFormat:@"%@,", NSStringFromClass([second class])];
        }
        [text appendString:@") "];
    }
    [text appendString:@"]"];
    return text;
}

// 目标色：与功能键（123 / 删除）一致的中灰 (#8B8B8B)
static UIColor *KDKeycapTargetColor(void)
{
    return [UIColor colorWithRed:0.545 green:0.545 blue:0.545 alpha:1.0];
}

static void KDCollectKeyViews(UIView *view, NSMutableArray<UIView *> *out)
{
    if (view == nil) {
        return;
    }
    const char *name = class_getName([view class]);
    if (name != NULL && strstr(name, "KeyView") != NULL) {
        [out addObject:view];
    }
    for (UIView *subview in view.subviews) {
        KDCollectKeyViews(subview, out);
    }
}

// 把键盘上所有键帽统一成同一个灰色（字母键、空格、选拼音、功能键一起）。
// v14 起不再由定时器调用（键帽颜色已由 K2 的 UIKBKeyView hook 统一），
// 代码保留供排查使用。
__attribute__((unused)) static void KDUnifyKeycapColors(void)
{
    if (!KDIsEnabled() || ![NSThread isMainThread]) {
        return;
    }
    NSMutableArray<UIView *> *keyViews = [NSMutableArray array];
    // 优先从最近捕获的 UIKeyboardLayoutStar 实例往下找
    UIView *layoutView = (UIView *)KDLastKeyboardLayoutView;
    if ([layoutView isKindOfClass:[UIView class]]) {
        KDCollectKeyViews(layoutView, keyViews);
    }
    if (keyViews.count == 0) {
        for (UIWindow *window in KDAllWindows()) {
            KDCollectKeyViews(window, keyViews);
        }
    }
    if (keyViews.count == 0) {
        KDRecord("K: 未找到键帽视图");
        return;
    }

    UIColor *target = KDKeycapTargetColor();
    int applied = 0;
    for (UIView *keyView in keyViews) {
        keyView.backgroundColor = target;
        if (keyView.layer.cornerRadius <= 0.0) {
            keyView.layer.cornerRadius = 5.0;
            keyView.layer.masksToBounds = YES;
        }
        for (UIView *subview in keyView.subviews) {
            const char *subName = class_getName([subview class]);
            if (subName == NULL) {
                continue;
            }
            if (strstr(subName, "Backdrop") != NULL ||
                strstr(subName, "Background") != NULL ||
                strstr(subName, "Shape") != NULL) {
                subview.backgroundColor = target;
            }
        }
        applied++;
    }
    KDRecord("K: 统一键帽颜色 %d 个视图", applied);
}

// 自检用：报告键帽视图的真实类名与子视图结构
static NSString *KDKeyViewReport(void)
{
    NSMutableArray<UIView *> *keyViews = [NSMutableArray array];
    UIView *layoutView = (UIView *)KDLastKeyboardLayoutView;
    if ([layoutView isKindOfClass:[UIView class]]) {
        KDCollectKeyViews(layoutView, keyViews);
    }
    for (UIWindow *window in KDAllWindows()) {
        KDCollectKeyViews(window, keyViews);
    }
    if (keyViews.count == 0) {
        return @"(none)";
    }
    NSMutableString *text = [NSMutableString stringWithFormat:@"count=%lu ", (unsigned long)keyViews.count];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (UIView *keyView in keyViews) {
        NSString *className = NSStringFromClass([keyView class]);
        if ([seen containsObject:className]) {
            continue;
        }
        [seen addObject:className];
        [text appendFormat:@"%@[", className];
        for (UIView *subview in keyView.subviews) {
            [text appendFormat:@"%@ ", NSStringFromClass([subview class])];
        }
        [text appendString:@"] "];
        if (seen.count >= 4) {
            break;
        }
    }
    return text;
}

static NSString *KDClassChain(id object)
{
    NSMutableString *text = [NSMutableString string];
    for (Class cls = object_getClass(object); cls != Nil && text.length < 240; cls = class_getSuperclass(cls)) {
        [text appendFormat:@"%@ < ", NSStringFromClass(cls)];
    }
    return text.length > 0 ? text : @"(?)";
}

static NSString *KDMethodListContaining(Class cls, const char *keyword)
{
    if (cls == Nil) {
        return @"(nil)";
    }
    NSMutableString *text = [NSMutableString string];
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    if (methods == NULL) {
        return @"(none)";
    }
    for (unsigned int i = 0; i < count; i++) {
        const char *name = sel_getName(method_getName(methods[i]));
        if (keyword != NULL && strcasestr(name, keyword) == NULL) {
            continue;
        }
        [text appendFormat:@"%s ", name];
    }
    free(methods);
    return text.length > 0 ? text : @"(none)";
}

static NSString *KDClassMethodList(Class cls)
{
    if (cls == Nil) {
        return @"(nil)";
    }
    Class metaClass = object_getClass(cls);
    NSMutableString *text = [NSMutableString string];
    unsigned int count = 0;
    Method *methods = class_copyMethodList(metaClass, &count);
    if (methods == NULL) {
        return @"(none)";
    }
    for (unsigned int i = 0; i < count; i++) {
        const char *name = sel_getName(method_getName(methods[i]));        if (strncmp(name, "set", 3) == 0) {
            continue;
        }
        [text appendFormat:@"%s ", name];
    }
    free(methods);
    return text.length > 0 ? text : @"(none)";
}

static NSString *KDSelectorList(Class cls)
{
    if (cls == Nil) {
        return @"(nil)";
    }
    NSMutableString *text = [NSMutableString string];
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    if (methods == NULL) {
        return @"(none)";
    }
    for (unsigned int i = 0; i < count; i++) {
        const char *name = sel_getName(method_getName(methods[i]));
        if (strstr(name, "Appearance") != NULL || strstr(name, "Dark") != NULL || strstr(name, "Style") != NULL) {
            [text appendFormat:@"%s ", name];
        }
    }
    free(methods);
    return text.length > 0 ? text : @"(none)";
}

static UIView *KDFindFirstResponder(UIView *view)
{
    if (view == nil) {
        return nil;
    }
    if (view.isFirstResponder) {
        return view;
    }
    for (UIView *subview in view.subviews) {
        UIView *found = KDFindFirstResponder(subview);
        if (found != nil) {
            return found;
        }
    }
    return nil;
}

static NSString *KDCollectDiagnostics(void)
{
    NSMutableString *text = [NSMutableString string];
    [text appendString:@"=== KeyboardDarkOnly v15 自检 ===\n"];
    [text appendFormat:@"renderConfigOverridden: %@\n", KDRenderConfigOverridden ? @"YES" : @"NO"];
    [text appendFormat:@"renderConfigClass: %@\n", NSStringFromClass(KDFindRenderConfigClass())];
    [text appendFormat:@"UIKBRenderConfig classMethods: %@\n", KDClassMethodList(KDFindRenderConfigClass())];
    [text appendFormat:@"kbRenderConfig[background]: %@\n", KDMethodListContaining(NSClassFromString(@"UIKBRenderConfig"), "background")];
    [text appendFormat:@"kbRenderConfig[color]: %@\n", KDMethodListContaining(NSClassFromString(@"UIKBRenderConfig"), "color")];
    [text appendFormat:@"keyViews: %@\n", KDKeyViewReport()];
    [text appendFormat:@"kbImpl[render]: %@\n", KDMethodListContaining(NSClassFromString(@"UIKeyboardImpl"), "render")];
    [text appendFormat:@"stateMgr[render]: %@\n", KDMethodListContaining(NSClassFromString(@"UIKeyboardStateManager"), "render")];
    [text appendFormat:@"bundle: %@\n", [[NSBundle mainBundle] bundleIdentifier]];
    [text appendFormat:@"ios: %@\n", [[UIDevice currentDevice] systemVersion]];

    NSArray<NSString *> *classNames = @[
        @"UIKeyboardImpl", @"UIKeyboardStateManager", @"_UIKeyboardStateManager",
        @"UIKeyboard", @"UIKeyboardLayout", @"UITextEffectsWindow", @"UIKeyboardWindow"
    ];
    [text appendString:@"classes: "];
    for (NSString *name in classNames) {
        [text appendFormat:@"%@=%@ ", name, NSClassFromString(name) != Nil ? @"Y" : @"N"];
    }
    [text appendString:@"\n"];

    [text appendFormat:@"uiKeyboardImpl sel: %@\n", KDSelectorList(NSClassFromString(@"UIKeyboardImpl"))];
    [text appendFormat:@"stateManager sel: %@\n", KDSelectorList(NSClassFromString(@"UIKeyboardStateManager"))];

    NSArray<UIWindow *> *windows = KDAllWindows();
    [text appendString:@"windows: "];
    for (UIWindow *window in windows) {
        [text appendFormat:@"%@(style=%ld) ", NSStringFromClass([window class]), (long)window.overrideUserInterfaceStyle];
    }
    [text appendString:@"\n"];

    UIView *responder = nil;
    for (UIWindow *window in windows) {
        responder = KDFindFirstResponder(window);
        if (responder != nil) {
            break;
        }
    }
    if (responder != nil) {
        [text appendFormat:@"firstResponder chain: %@\n", KDClassChain(responder)];
        [text appendFormat:@"respondsToSetKeyboardAppearance: %@\n",
            [responder respondsToSelector:@selector(setKeyboardAppearance:)] ? @"YES" : @"NO"];
        NSString *appearance = @"n/a";
        Method getter = class_getInstanceMethod(object_getClass(responder), @selector(keyboardAppearance));
        if (getter != NULL) {
            NSInteger (*getAppearance)(id, SEL) = (NSInteger (*)(id, SEL))method_getImplementation(getter);
            appearance = [NSString stringWithFormat:@"%ld", (long)getAppearance(responder, @selector(keyboardAppearance))];
        }
        [text appendFormat:@"firstResponder: %@ appearance=%@\n", NSStringFromClass([responder class]), appearance];
    } else {
        [text appendString:@"firstResponder: (none)\n"];
    }

    [text appendFormat:@"lightKeyboardHook: %d keyViewCalls: %d\n",
        (int)(KDGetOwnMethod(KDFindRenderConfigClass(), @selector(lightKeyboard)) != NULL ? 1 : 0),
        KDKeyViewColorHookCalls];
    [text appendFormat:@"layoutView: %@\n", KDLastKeyboardLayoutView != nil ? NSStringFromClass([KDLastKeyboardLayoutView class]) : @"(none)"];
    [text appendFormat:@"layoutTree: %@\n", KDSubviewsReport((UIView *)KDLastKeyboardLayoutView)];

    [text appendFormat:@"dockRef: %@\n", KDLastDockReferenceName != nil ? KDLastDockReferenceName : @"(none)"];
    [text appendFormat:@"dockTree:\n%@", KDLastDockTree != nil ? KDLastDockTree : @"(none)\n"];

    [text appendString:@"-- hook --\n"];
    NSString *traceText = [[NSString alloc] initWithUTF8String:KDInstallTrace];
    [text appendString:(traceText != nil ? traceText : @"")];
    return text;
}

// 不用 presentViewController（微信这类 App 的 root 控制器常在展示其他控制器，导致 present 失败、
// 自检根本弹不出来），改为直接把面板贴在 keyWindow 上，保证一定能看到。
static void KDShowDiagnostic(NSString *text)
{
    KDLog(@"%@", text);

    NSString *documents = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    NSString *path = [documents stringByAppendingPathComponent:@"KeyboardDarkOnly-diag.txt"];
    [[text dataUsingEncoding:NSUTF8StringEncoding] writeToFile:path atomically:YES];

    if (![NSThread isMainThread]) {
        return;
    }
    UIWindow *target = nil;
    for (UIWindow *window in KDAppWindows()) {
        if (window.isKeyWindow) {
            target = window;
            break;
        }
    }
    if (target == nil) {
        for (UIWindow *window in KDAppWindows()) {
            if (window.rootViewController != nil) {
                target = window;
                break;
            }
        }
    }
    if (target == nil) {
        KDLog(@"没有可用 window，自检无法显示");
        return;
    }

    CGFloat width = target.bounds.size.width - 20.0;
    CGFloat height = MIN(target.bounds.size.height * 0.6, 460.0);
    UITextView *panel = [[UITextView alloc] initWithFrame:CGRectMake(10.0, 60.0, width, height)];
    panel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.94];
    panel.textColor = [UIColor whiteColor];
    panel.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    panel.editable = NO;
    panel.selectable = YES;
    panel.alwaysBounceVertical = YES;
    panel.layer.cornerRadius = 12.0;
    panel.layer.masksToBounds = YES;
    panel.textContainerInset = UIEdgeInsetsMake(12.0, 12.0, 12.0, 12.0);
    panel.text = [text stringByAppendingString:@"\n\n（60 秒后自动关闭，可截图或长按复制）"];
    [target addSubview:panel];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       [panel removeFromSuperview];
                   });
}

// v9 起默认不显示自检面板（代码保留，需要排查时手动重新启用）
__attribute__((unused)) static void KDScheduleDiagnostic(void)
{
    if (KDDiagnosticStarted) {
        return;
    }
    KDDiagnosticStarted = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        @autoreleasepool {
            KDShowDiagnostic(KDCollectDiagnostics());
        }
    });
}

#pragma mark - 安装

// 收集类名包含指定关键字的视图（用于键盘弹出时主动补刷，不依赖 Hook 时机）
static void KDCollectViewsByName(UIView *view, const char *needle, NSMutableArray<UIView *> *out, int depth)
{
    if (view == nil || depth > 14) {
        return;
    }
    const char *name = class_getName([view class]);
    if (name != NULL && strstr(name, needle) != NULL) {
        [out addObject:view];
    }
    for (UIView *subview in view.subviews) {        KDCollectViewsByName(subview, needle, out, depth + 1);
    }
}

// 键盘每次弹出都主动补一次：插入工具条 + 按深色配置重刷键帽。
static void KDRefreshKeyboardVisuals(void)
{
    if (!KDIsEnabled() || ![NSThread isMainThread]) {
        return;
    }
    NSMutableArray<UIView *> *docks = [NSMutableArray array];
    NSMutableArray<UIView *> *planes = [NSMutableArray array];
    for (UIWindow *window in KDAllWindows()) {
        KDCollectViewsByName(window, "KeyboardDockView", docks, 0);
        KDCollectViewsByName(window, "KeyplaneView", planes, 0);
    }
    for (UIView *dock in docks) {
        KDEnsureDockToolbar(dock);
    }
    for (UIView *plane in planes) {
        KDSweepKeyplane(plane);
    }
}

// 默认跳过全类枚举：A/B/C 会遍历全部已加载类（数千个）并生成大量 block trampoline，
// 在启动阶段占用主线程，表现就是“进 App 先卡一下”。
// 需要这两条辅助路径时，写 KeyboardDarkOnlyEnableHeavyHooks = YES。
static BOOL KDShouldSkipHeavyHooks(void)
{
    id enable = [[NSUserDefaults standardUserDefaults] objectForKey:@"KeyboardDarkOnlyEnableHeavyHooks"];
    if ([enable respondsToSelector:@selector(boolValue)]) {
        return ![enable boolValue];
    }
    id skip = [[NSUserDefaults standardUserDefaults] objectForKey:@"KeyboardDarkOnlySkipHeavyHooks"];
    if ([skip respondsToSelector:@selector(boolValue)]) {
        return [skip boolValue];
    }
    return YES;
}

// 第一阶段：只 Hook 已知系统类，不遍历全局类，可以尽早执行
static int KDInstallCoreHooks(void)
{
    int total = 0;
    total += KDInstallConfigForAppearanceHook();
    total += KDInstallLightKeyboardOffHook();
    total += KDInstallRenderConfigOverride();
    total += KDInstallRenderConfigProviderOverride();
    total += KDInstallKeyViewColorHook();
    total += KDInstallKeyplaneSweepHook();
    total += KDInstallLayoutCaptureHook();
    total += KDInstallDockToolbarHook();
    return total;
}

// 第二阶段：全类枚举（较重），延后执行避免干扰宿主启动
static void KDInstallHeavyHooks(void)
{
    int a = KDInstallBecomeFirstResponderHooks();
    int b = KDInstallSetAppearanceHooks();
    int c = KDInstallKeyboardClassSetters();
    KDRecord("heavy: A=%d B=%d C=%d", a, b, c);
    KDLog(@"枚举类 hook 安装完成 A=%d B=%d C=%d", a, b, c);
}

static void KDInstallHooks(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @autoreleasepool {
            if (!KDIsEnabled()) {
                KDLog(@"开关为关闭状态，未安装任何 hook");
                return;
            }

            int core = KDInstallCoreHooks();
            KDRecord("core: %d", core);
            KDLog(@"核心 hook 安装完成 %d 项（已能保证首次弹键盘生效）", core);

            KDInstalledCoreCount = core;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                               KDShowLaunchCard();
                           });

            if (KDShouldSkipHeavyHooks()) {
                KDRecord("heavy: skipped (global mode)");
                KDLog(@"全局模式：已跳过全类枚举 A/B/C，仅保留键盘渲染层 Hook");
            } else {
                // 即使显式开启，也放到后台队列，避免卡住主线程启动
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                               dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                                   @autoreleasepool {
                                       KDInstallHeavyHooks();
                                   }
                               });
            }

            NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
            [center addObserverForName:UIKeyboardWillShowNotification
                                object:nil
                                 queue:[NSOperationQueue mainQueue]
                            usingBlock:^(NSNotification *note) {
                                KDApplyDarkToKeyboardWindows();
                                KDRefreshKeyboardVisuals();
                            }];
            [center addObserverForName:UIKeyboardDidShowNotification
                                object:nil
                                 queue:[NSOperationQueue mainQueue]
                            usingBlock:^(NSNotification *note) {
                                KDApplyDarkToKeyboardWindows();
                                KDRefreshKeyboardVisuals();
                                // 键盘布局可能在此之后重建视图，再补一次
                                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                                               dispatch_get_main_queue(), ^{
                                                   KDApplyDarkToKeyboardWindows();
                                                   KDRefreshKeyboardVisuals();
                                               });
                            }];
            // 键盘显示前也可能已经存在窗口，先尝试一次
            dispatch_async(dispatch_get_main_queue(), ^{
                KDApplyDarkToKeyboardWindows();
                KDRefreshKeyboardVisuals();
            });
        }
    });
}

static void KDTryInstall(int attempt);

static void KDTryInstall(int attempt)
{
    if (NSClassFromString(@"UIResponder") != Nil && NSClassFromString(@"UIView") != Nil) {
        KDInstallHooks();
        return;
    }
    if (attempt >= 10) {
        KDLog(@"UIKit 始终未就绪，放弃安装");
        KDShowBanner(@"KeyboardDarkOnly v9 已加载，但 UIKit 未就绪，hook 未安装");
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       KDTryInstall(attempt + 1);
                   });
}

__attribute__((constructor)) static void KDEntry(void)
{
    @autoreleasepool {
        KDLog(@"KeyboardDarkOnly v20 已加载");
        // 第一阶段立即安装：只针对已知系统类（不做全类枚举），
        // 不会像早期版本那样提前触发宿主类 +initialize 导致启动闪退。
        if (NSClassFromString(@"UIView") == Nil || NSClassFromString(@"UIResponder") == Nil) {
            KDTryInstall(0);
            return;
        }
        // 不在 dyld 初始化阶段做 Hook 安装与类枚举，挪到首个 runloop 之后，
        // 避免占用启动关键路径（实现在启动时会“先卡一下”）。
        dispatch_async(dispatch_get_main_queue(), ^{
            KDInstallHooks();
        });
    }
}
