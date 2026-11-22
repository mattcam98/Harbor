#import "CatalogIcon.h"
#import <objc/message.h>

// CoreUI's catalog and image, as far as they are used here. Private, so
// reached by name, and each step checked before the next.
//
// An app icon in a compiled catalog is a set of sizes, or since iOS 26 a
// stack of layers, not a plain image: looking it up by name as an image
// finds an entry without a picture (what made UIKit stop on Instagram).
// CoreUI's icon lookup renders the picture, given the device type and the
// size wanted. Checked in the iOS 27.2 simulator against Flighty 3.4.2's
// catalog (AppIcon) and Instagram 454's (Prod, layered): both 1024 pixels.
static SEL HarborInitWithURL(void) { return NSSelectorFromString(@"initWithURL:error:"); }
static SEL HarborIconLookup(void) {
    return NSSelectorFromString(@"iconImageWithName:scaleFactor:deviceIdiom:deviceSubtype:displayGamut:"
                                @"layoutDirection:sizeClassHorizontal:sizeClassVertical:desiredSize:");
}
static SEL HarborCGImage(void) { return NSSelectorFromString(@"image"); }

/// The size an icon is drawn at in Harbor, in points.
static const CGFloat HarborIconPoints = 60;

@implementation HarborCatalogIcon

+ (UIImage *)iconInCatalogAt:(NSURL *)catalogURL named:(NSArray<NSString *> *)names {
    Class catalogClass = NSClassFromString(@"CUICatalog");
    if (!catalogClass || ![catalogClass instancesRespondToSelector:HarborInitWithURL()]
        || ![catalogClass instancesRespondToSelector:HarborIconLookup()]
        || ![NSFileManager.defaultManager fileExistsAtPath:catalogURL.path]) {
        return nil;
    }
    // CoreUI's device types: 1 iPhone, 2 iPad.
    long idiom = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad ? 2 : 1;
    CGFloat scale = UIScreen.mainScreen.scale;
    CGImageRef best = NULL;
    @try {
        NSError *error = nil;
        id catalog = ((id (*)(id, SEL, NSURL *, NSError **))objc_msgSend)(
            [catalogClass alloc], HarborInitWithURL(), catalogURL, &error);
        if (!catalog) {
            return nil;
        }
        for (NSString *name in names) {
            id named = ((id (*)(id, SEL, NSString *, double, long, long, long, long, long, long, CGSize))objc_msgSend)(
                catalog, HarborIconLookup(), name, (double)scale, idiom, 0L, 0L, 0L, 0L, 0L,
                CGSizeMake(HarborIconPoints, HarborIconPoints));
            if (!named || ![named respondsToSelector:HarborCGImage()]) {
                continue;
            }
            CGImageRef image = ((CGImageRef (*)(id, SEL))objc_msgSend)(named, HarborCGImage());
            if (image && CGImageGetWidth(image) > (best ? CGImageGetWidth(best) : 0)) {
                CGImageRelease(best);
                best = CGImageRetain(image);
            }
        }
    } @catch (NSException *exception) {
        NSLog(@"[Harbor] Could not read an icon from %@: %@", catalogURL.lastPathComponent, exception.reason);
        CGImageRelease(best);
        return nil;
    }
    if (!best) {
        return nil;
    }
    // Drawn at the icon's size in points, whatever its pixels.
    CGFloat pixels = CGImageGetWidth(best);
    UIImage *icon = [UIImage imageWithCGImage:best scale:pixels / HarborIconPoints orientation:UIImageOrientationUp];
    CGImageRelease(best);
    return icon;
}

@end
