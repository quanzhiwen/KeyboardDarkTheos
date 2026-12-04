#import <UIKit/UIKit.h>

// 只声明用得到的 PSListController 接口（Preferences 私有框架）
@interface PSListController : UIViewController
@property (nonatomic, retain) NSArray *specifiers;
- (void)reloadSpecifiers;
@end
