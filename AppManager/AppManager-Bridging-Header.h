#import <Foundation/Foundation.h>

@interface LSApplicationWorkspace : NSObject
+ (instancetype)defaultWorkspace;
- (BOOL)openApplicationWithBundleID:(NSString *)bundleID;
@end

#import "GrappaHelper.h"

#include "../GoBridge/libPancakeIPATool.h"
