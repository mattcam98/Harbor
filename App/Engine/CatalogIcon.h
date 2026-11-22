#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Reads an app's icon out of its compiled asset catalog (Assets.car)
/// without UIKit, which stops the process when a catalog icon has no
/// picture it can use (Instagram 454 did). Asks CoreUI, which UIKit uses
/// underneath, for each of `names` at 3x, 2x and 1x, keeps only images
/// CoreUI actually produced, and returns the largest, or nil. Anything
/// CoreUI throws is caught.
@interface HarborCatalogIcon : NSObject
+ (nullable UIImage *)iconInCatalogAt:(NSURL *)catalog named:(NSArray<NSString *> *)names;
@end

NS_ASSUME_NONNULL_END
