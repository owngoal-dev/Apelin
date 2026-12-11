#import "ApelinLogReaderSPI.h"
#import <dlfcn.h>
#import <objc/message.h>

static id ApelinEventObject(id event, NSString *name) {
    // Events are forwarding proxies: respondsToSelector: returns NO even for forwarded properties.
    return ((id (*)(id, SEL))objc_msgSend)(event, NSSelectorFromString(name));
}

static NSString *ApelinEventString(id event, NSString *name) {
    id value = ApelinEventObject(event, name);
    return [value isKindOfClass:NSString.class] ? value : @"";
}

@interface ApelinLiveStream : NSObject
@property(nonatomic, strong) id stream;
@property(nonatomic, strong) NSLock *lock;
@property(nonatomic) BOOL finished;
@end

@implementation ApelinLiveStream
@end

id ApelinLogLiveStreamOpen(ApelinLogEventHandler handler, NSString **failure) {
    dlopen("/System/Library/PrivateFrameworks/LoggingSupport.framework/LoggingSupport", RTLD_NOW);
    Class streamClass = NSClassFromString(@"OSLogEventLiveStream");
    SEL setHandler = NSSelectorFromString(@"setEventHandler:");
    SEL activate = NSSelectorFromString(@"activate");
    SEL invalidate = NSSelectorFromString(@"invalidate");
    id stream = streamClass ? [[streamClass alloc] init] : nil;
    if (!stream || ![stream respondsToSelector:setHandler] || ![stream respondsToSelector:activate]
        || ![stream respondsToSelector:invalidate]) {
        if (failure) *failure = @"The unified log live stream is not available on this system.";
        return nil;
    }

    ApelinLiveStream *open = [ApelinLiveStream new];
    open.stream = stream;
    open.lock = [NSLock new];
    SEL typeSelector = NSSelectorFromString(@"logType");
    SEL pidSelector = NSSelectorFromString(@"processIdentifier");
    __weak ApelinLiveStream *gate = open;

    void (^eventHandler)(id) = ^(id event) {
        @autoreleasepool {
            ApelinLiveStream *strong = gate;
            if (!strong) return;
            id message = ApelinEventObject(event, @"composedMessage");
            if (![message isKindOfClass:NSString.class]) return;
            uint8_t type = (uint8_t)(((unsigned long long (*)(id, SEL))objc_msgSend)(event, typeSelector) & 0xFF);
            int pid = ((int (*)(id, SEL))objc_msgSend)(event, pidSelector);
            id date = ApelinEventObject(event, @"date");
            NSString *process = ApelinEventString(event, @"process");
            NSString *subsystem = ApelinEventString(event, @"subsystem");
            NSString *category = ApelinEventString(event, @"category");
            [strong.lock lock];
            if (!strong.finished) {
                BOOL more = handler(
                    [date isKindOfClass:NSDate.class] ? date : nil,
                    process,
                    pid,
                    subsystem,
                    category,
                    type,
                    message
                );
                if (!more) strong.finished = YES;
            }
            [strong.lock unlock];
        }
    };

    ((void (*)(id, SEL, id))objc_msgSend)(stream, setHandler, eventHandler);
    ((void (*)(id, SEL))objc_msgSend)(stream, activate);
    return open;
}

void ApelinLogLiveStreamClose(id stream) {
    ApelinLiveStream *open = stream;
    // Close gate before invalidating so an in-flight event skips the handler.
    [open.lock lock];
    open.finished = YES;
    [open.lock unlock];
    ((void (*)(id, SEL))objc_msgSend)(open.stream, NSSelectorFromString(@"invalidate"));
}
