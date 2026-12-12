#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
@protocol IPadDirectTransport
- (NSDictionary *)writerStatus;
- (BOOL)hostBondValid;
- (BOOL)hostDetached;
- (nullable id<IPadDirectTransport>)pairedHostNamed:(NSString *)name address:(NSString *)address logID:(NSString *)logID NS_SWIFT_NAME(pairedHost(name:address:logID:));
- (BOOL)parkHostChannels;
- (BOOL)resumeHostChannels;
- (void)checkRecoveryWithListenerAvailable:(BOOL)available occupied:(BOOL)occupied NS_SWIFT_NAME(checkRecovery(listenerAvailable:occupied:));
- (nullable NSObject *)writerSession;
- (BOOL)writerCaps;
- (BOOL)sendWriterReport:(NSData *)data session:(NSObject *)session NS_SWIFT_NAME(sendWriterReport(_:session:));
@end
extern NSInteger IPadHIDGetReport(const uint8_t *bytes, NSInteger count, uint8_t leds, uint8_t *output, NSInteger capacity);
extern int IPadStartDirectWorker(void *object, const char *runDirectory);
NS_ASSUME_NONNULL_END
