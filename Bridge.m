#import "Bridge.h"
#import <objc/runtime.h>
#import <dlfcn.h>
#import <CoreGraphics/CoreGraphics.h>

static id readObject(id target, const char *name) {
    SEL selector = sel_registerName(name);
    NSMethodSignature *signature = [target methodSignatureForSelector:selector];
    if (signature.numberOfArguments != 2 || signature.methodReturnType[0] != '@') {
        return nil;
    }
    IMP implementation = [target methodForSelector:selector];
    return ((id (*)(id, SEL))implementation)(target, selector);
}

static BOOL takesObjects(NSMethodSignature *signature, NSUInteger count) {
    if (signature.numberOfArguments != count || signature.methodReturnType[0] != 'v') {
        return NO;
    }
    for (NSUInteger index = 2; index < count; index++) {
        if ([signature getArgumentTypeAtIndex:index][0] != '@') {
            return NO;
        }
    }
    return YES;
}

@implementation SidecarBridge
+ (id)manager {
    static void *framework;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        framework = dlopen("/System/Library/PrivateFrameworks/SidecarCore.framework/SidecarCore",
                           RTLD_LAZY | RTLD_LOCAL);
    });
    return framework ? readObject(NSClassFromString(@"SidecarDisplayManager"), "sharedManager") : nil;
}

+ (NSArray *)devices:(id)manager connected:(BOOL)connected {
    id list = readObject(manager, connected ? "connectedDevices" : "devices");
    return [list isKindOfClass:NSArray.class] ? [list copy] : nil;
}

+ (NSString *)name:(id)device {
    id name = readObject(device, "name");
    return [name isKindOfClass:NSString.class] ? name : nil;
}

+ (NSNumber *)status:(id)device {
    if (![device respondsToSelector:sel_registerName("status")]) {
        return nil;
    }
    @try {
        id status = [device valueForKey:@"status"];
        return [status isKindOfClass:NSNumber.class] ? status : nil;
    } @catch (NSException *exception) {
        return nil;
    }
}

+ (BOOL)request:(id)manager device:(id)device connect:(BOOL)connect wired:(BOOL)wired
     completion:(void (^)(NSError *))completion {
    if (connect && wired) {
        id config = [[NSClassFromString(@"SidecarDisplayConfig") alloc] init];
        SEL transport = sel_registerName("setTransport:");
        NSMethodSignature *signature = [config methodSignatureForSelector:transport];
        if (signature.numberOfArguments != 3 || signature.methodReturnType[0] != 'v') {
            return NO;
        }
        char argument = [signature getArgumentTypeAtIndex:2][0];
        if (argument != 'q' && argument != 'Q' && argument != 'i' && argument != 'I') {
            return NO;
        }

        SEL selector = sel_registerName("connectToDevice:withConfig:completion:");
        if (!takesObjects([manager methodSignatureForSelector:selector], 5)) {
            return NO;
        }
        IMP setTransport = [config methodForSelector:transport];
        if (argument == 'i' || argument == 'I') {
            ((void (*)(id, SEL, int32_t))setTransport)(config, transport, 2);
        } else {
            ((void (*)(id, SEL, int64_t))setTransport)(config, transport, 2);
        }
        IMP implementation = [manager methodForSelector:selector];
        ((void (*)(id, SEL, id, id, id))implementation)(manager, selector, device, config, completion);
        return YES;
    }

    SEL selector = sel_registerName(connect ? "connectToDevice:completion:"
                                           : "disconnectFromDevice:completion:");
    if (!takesObjects([manager methodSignatureForSelector:selector], 4)) {
        return NO;
    }
    IMP implementation = [manager methodForSelector:selector];
    ((void (*)(id, SEL, id, id))implementation)(manager, selector, device, completion);
    return YES;
}
// CoreGraphics owns the virtual display for the lifetime of the returned object.
+ (id)temporaryDisplay {
    id descriptor = [[NSClassFromString(@"CGVirtualDisplayDescriptor") alloc] init];
    id settings = [[NSClassFromString(@"CGVirtualDisplaySettings") alloc] init];
    id mode = [NSClassFromString(@"CGVirtualDisplayMode") alloc];
    id display = [NSClassFromString(@"CGVirtualDisplay") alloc];
    if (!descriptor || !settings || !mode || !display) {
        return nil;
    }
    @try {
        [descriptor setValue:@"随行临时显示器" forKey:@"name"];
        [descriptor setValue:dispatch_get_main_queue() forKey:@"queue"];
        [descriptor setValue:@1920 forKey:@"maxPixelsWide"];
        [descriptor setValue:@1080 forKey:@"maxPixelsHigh"];
        [descriptor setValue:@0x5449 forKey:@"vendorID"];
        [descriptor setValue:@1 forKey:@"productID"];
        [descriptor setValue:@1 forKey:@"serialNum"];
        [descriptor setValue:[NSValue valueWithSize:NSMakeSize(508, 286)] forKey:@"sizeInMillimeters"];

        SEL modeInit = sel_registerName("initWithWidth:height:refreshRate:");
        SEL displayInit = sel_registerName("initWithDescriptor:");
        SEL apply = sel_registerName("applySettings:");
        if (![mode respondsToSelector:modeInit] || ![display respondsToSelector:displayInit] ||
            ![display respondsToSelector:apply]) {
            return nil;
        }
        mode = ((id (*)(id, SEL, uint32_t, uint32_t, double))[mode methodForSelector:modeInit])
            (mode, modeInit, 1920, 1080, 60.0);
        if (!mode) {
            return nil;
        }
        [settings setValue:@[mode] forKey:@"modes"];
        display = ((id (*)(id, SEL, id))[display methodForSelector:displayInit])
            (display, displayInit, descriptor);
        if (display && ((BOOL (*)(id, SEL, id))[display methodForSelector:apply])(display, apply, settings)) {
            return display;
        }
    } @catch (NSException *exception) {
        return nil;
    }
    return nil;
}

+ (uint32_t)displayID:(id)display {
    SEL selector = sel_registerName("displayID");
    if (![display respondsToSelector:selector]) {
        return 0;
    }
    return ((uint32_t (*)(id, SEL))[display methodForSelector:selector])(display, selector);
}
@end
