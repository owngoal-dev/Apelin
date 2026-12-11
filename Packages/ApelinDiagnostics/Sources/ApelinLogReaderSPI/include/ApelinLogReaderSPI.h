#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// One event off the live stream (`type` is os_log_type_t). Return NO to stop early.
typedef BOOL (^ApelinLogEventHandler)(
    NSDate *_Nullable date,
    NSString *process,
    int pid,
    NSString *subsystem,
    NSString *category,
    uint8_t type,
    NSString *message
);

/// Opens LoggingSupport's `OSLogEventLiveStream`. Returns nil and sets `failure` if unavailable.
id _Nullable ApelinLogLiveStreamOpen(ApelinLogEventHandler handler, NSString *_Nullable *_Nullable failure);

/// Closes an open stream; no handler call occurs after return.
void ApelinLogLiveStreamClose(id stream);

NS_ASSUME_NONNULL_END
