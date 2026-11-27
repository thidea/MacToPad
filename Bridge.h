#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface SidecarBridge : NSObject
+ (nullable id)manager;
+ (nullable NSArray *)devices:(id)manager connected:(BOOL)connected;
+ (nullable NSString *)name:(id)device;
+ (nullable NSNumber *)status:(id)device;
+ (BOOL)request:(id)manager
         device:(id)device
        connect:(BOOL)connect
          wired:(BOOL)wired
     completion:(void (^ _Nonnull)(NSError * _Nullable))completion;
+ (nullable id)temporaryDisplay;
+ (uint32_t)displayID:(id)display;
@end

NS_ASSUME_NONNULL_END
