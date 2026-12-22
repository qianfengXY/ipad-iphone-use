#import <CoreBluetooth/CoreBluetooth.h>
#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <objc/runtime.h>
#import <string.h>
#import <sys/sysctl.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>
#import "DirectTransport.h"

// The peer is obtained through the already paired IOBluetoothDevice and is checked against the configured address.
@protocol ClassicPeerAccess
+ (id)sharedInstance;
- (id)classicManager;
- (id)peers;
- (id)classicPeer;
- (NSString *)addressString;
- (id)connectL2CAPCallback;
- (void)setConnectL2CAPCallback:(id)callback;
- (void)openL2CAPChannel:(unsigned short)psm;
- (id)channelWithPSM:(unsigned short)psm;
@end

// The two socket endpoints belong to this process and to the two CBL2CAPChannel objects from its paired peer.
@protocol DirectChannelIdentity
- (int)socketFD;
- (UInt16)cid;
@end

static NSTimeInterval uptime(void) { return NSProcessInfo.processInfo.systemUptime; }
static NSString *wallTime(void) {
    NSISO8601DateFormatter *format=[NSISO8601DateFormatter new];
    format.formatOptions=NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    return [format stringFromDate:NSDate.date];
}

static NSString *normalized(NSString *address) {
    return [[address ?: @"" uppercaseString] stringByReplacingOccurrencesOfString:@"-" withString:@":"];
}

static NSString *callbackType(id callback) {
    if (!callback) return @"";
    // Clang Blocks ABI: the type signature follows the size and optional copy/dispose helpers.
    struct BlockHeader { void *isa; int flags; int reserved; void *invoke; const unsigned char *descriptor; };
    const struct BlockHeader *block=(__bridge const void *)callback;
    if ((block->flags & (1<<30)) == 0 || !block->descriptor) return @"";
    size_t offset=2*sizeof(unsigned long);
    if (block->flags & (1<<25)) offset+=2*sizeof(void *);
    const char *types=NULL;
    memcpy(&types,block->descriptor+offset,sizeof(types));
    return types ? [NSString stringWithUTF8String:types] : @"";
}

extern void IPadWatchApplicationParent(void);
static NSURL *appDirectory(NSString *key) {
    NSString *path = NSProcessInfo.processInfo.environment[key];
    if (![path hasPrefix:@"/"]) exit(64);
    return [NSURL fileURLWithPath:path isDirectory:YES];
}
static NSURL *base(void) { return appDirectory(@"IPADUSE_APP_LOGS"); }
static NSURL *runtimeDirectory(void) { return [appDirectory(@"IPADUSE_APP_SUPPORT") URLByAppendingPathComponent:@"run"]; }
static void save(NSString *file,NSDictionary *value) {
    NSData *data=[NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingPrettyPrinted error:NULL];
    [data writeToURL:[base() URLByAppendingPathComponent:file] options:NSDataWritingAtomic error:NULL];
}

typedef void (^ChannelCallback)(CBL2CAPChannel *, NSInteger);

@interface DirectSession : NSObject <NSStreamDelegate, IPadDirectTransport>
@property(strong) IOBluetoothDevice *device;
@property(strong) id<ClassicPeerAccess> peer;
@property(copy) NSString *address;
@property(copy) ChannelCallback installed;
@property(copy) ChannelCallback original;
@property(strong) NSMutableDictionary<NSNumber *, CBL2CAPChannel *> *channels;
@property(strong) NSMutableArray *events;
@property UInt16 pending;
@property BOOL aclHandled;
@property BOOL suspended;
@property UInt8 leds;
@property NSUInteger sentReports;
@property NSUInteger controlWrites;
@property NSUInteger incomingBytes;
@property(strong) NSMutableDictionary<NSNumber *,NSInputStream *> *readers;
@property(strong) NSMutableDictionary<NSNumber *,NSOutputStream *> *writers;
@property(copy) NSString *bindingHash;
@property(copy) NSString *phase;
@property(copy) NSString *attemptAt;
@property(copy) NSString *attemptResult;
@property(copy) NSString *outcome;
@property(copy) NSString *instanceID;
@property(copy) NSString *lastLoss;
@property(copy) NSString *lossReason;
@property(strong) IOBluetoothUserNotification *disconnectNotice;
@property(strong) NSMutableDictionary<NSNumber *,NSNumber *> *results;
@property NSUInteger attempts;
@property NSUInteger generation;
@property NSUInteger retryIndex;
@property NSTimeInterval retryAt;
@property NSTimeInterval deadline;
@property NSTimeInterval attemptBegan;
@property NSTimeInterval elapsed;
@property BOOL linkReady;
@property BOOL nativeLossSeen;
@property BOOL hostParked;
@property (copy) NSString *logID;
@end

@implementation DirectSession
- (void)event:(NSString *)action fields:(NSDictionary *)fields {
    NSMutableDictionary *row=[fields mutableCopy];
    row[@"event"]=action; row[@"time"]=@([NSDate date].timeIntervalSince1970);
    [self.events addObject:row];
    if (self.events.count > 256) [self.events removeObjectAtIndex:0];
    NSLog(@"Bluetooth %@ %@",action,fields);
    save(self.logID ? [NSString stringWithFormat:@"direct-%@.json",self.logID] : @"direct.json",@{@"pid":@(getpid()),@"control":@(self.channels[@17]!=nil),
        @"interrupt":@(self.channels[@19]!=nil),@"pending":@(self.pending),@"events":self.events});
}
- (BOOL)bindCallback {
    id previous=[self.peer connectL2CAPCallback];
    if (previous==self.installed && self.installed) return YES;
    if (previous && ![callbackType(previous) isEqual:@"v24@?0@\"CBL2CAPChannel\"8q16"]) {
        [self event:@"callback_signature_changed" fields:@{@"signature":callbackType(previous)}];return NO;
    }
    self.original=previous;
    __weak DirectSession *weakSelf=self;
    self.installed=^(CBL2CAPChannel *channel, NSInteger result){
        DirectSession *s=weakSelf;
        if (!s) return;
        ChannelCallback original=s.original;
        if (original) original(channel,result);
        if (NSThread.isMainThread) [s opened:channel result:result];
        else dispatch_sync(dispatch_get_main_queue(),^{ [s opened:channel result:result]; });
    };
    [self.peer setConnectL2CAPCallback:self.installed];
    return YES;
}
- (BOOL)prepare {
    self.channels=[NSMutableDictionary dictionary];self.events=[NSMutableArray array];self.phase=@"standby";
    self.readers=[NSMutableDictionary dictionary];self.writers=[NSMutableDictionary dictionary];
    self.results=[NSMutableDictionary dictionary];self.instanceID=NSUUID.UUID.UUIDString;self.retryAt=uptime()+2;
    self.disconnectNotice=[self.device registerForDisconnectNotification:self selector:@selector(disconnected:device:)];
    id<ClassicPeerAccess> ioPeer=[(id<ClassicPeerAccess>)self.device classicPeer];
    id coord=[(Class<ClassicPeerAccess>)NSClassFromString(@"IOBluetoothCoreBluetoothCoordinator") sharedInstance];
    id map=[(id<ClassicPeerAccess>)[(id<ClassicPeerAccess>)coord classicManager] peers];
    NSEnumerator *enumerator=[map respondsToSelector:@selector(objectEnumerator)] ? [map objectEnumerator] : nil;
    BOOL sameInManager=NO;
    for (id candidate in enumerator) if (candidate==ioPeer) {sameInManager=YES;break;}
    // The IOBluetoothDevice returns the coordinator-owned peer used by the successful baseband callback.
    if (![(id)ioPeer isKindOfClass:NSClassFromString(@"CBClassicPeer")] ||
        ![normalized([ioPeer addressString]) isEqual:self.address]) return NO;
    self.peer=ioPeer;
    Method method=class_getInstanceMethod([(id)ioPeer class],@selector(openL2CAPChannel:));
    if (!method || strcmp(method_getTypeEncoding(method),"v20@0:8S16")) return NO;
    char build[128]={0};
    size_t length=sizeof(build);
    if (sysctlbyname("kern.osversion",build,&length,NULL,0)!=0) return NO;
    // Only bind the private callback on systems with the expected ABI.
    if (strcmp(build, "25G83") && strcmp(build, "26B131") && strcmp(build, "26C62")) return NO;
    if (!sameInManager || ![self bindCallback]) return NO;
    [self event:@"prepared" fields:@{@"pinnedPairedPeer":@YES,@"identityInCoordinatorPeers":@(sameInManager),
        @"mapType":map?NSStringFromClass([map class]):@"",@"openEncoding":@(method_getTypeEncoding(method)),
        @"callbackSignature":@"v24@?0@\"CBL2CAPChannel\"8q16"}];
    return YES;
}
- (void)request:(UInt16)psm {
    self.pending=psm; self.deadline=uptime()+12;
    [self.peer openL2CAPChannel:psm];
}
- (void)connectionComplete:(IOBluetoothDevice *)device status:(IOReturn)status {
    if (self.hostParked || self.aclHandled || ![self.phase isEqual:@"acl_pending"] ||
        (device!=self.device && ![normalized(device.addressString) isEqual:self.address])) return;
    self.aclHandled=YES;
    if (status!=kIOReturnSuccess) { [self fail:[NSString stringWithFormat:@"ACL 完成错误 %d",status] code:status stage:@"acl_callback" psm:0]; return; }
    NSTimeInterval arrived=NSProcessInfo.processInfo.systemUptime;
    if (![self bindCallback]) { [self fail:@"连接回调的框架类型不兼容" code:-1 stage:@"callback_abi" psm:0]; return; }
    NSTimeInterval submitted=NSProcessInfo.processInfo.systemUptime;
    self.phase=@"opening";
    [self request:0x11];
    [self event:@"open_control" fields:@{@"aclCallbackRC":@(status),@"sameDevice":@(device==self.device),
        @"psm":@17,@"callbackToSubmitUs":@((submitted-arrived)*1e6)}];
}
- (void)opened:(CBL2CAPChannel *)channel result:(NSInteger)result {
    UInt16 expected=self.pending;
    UInt16 psm=channel ? channel.PSM : 0;
    if (!expected) return;
    id source=channel.peer;
    BOOL matches=channel && (source==self.peer || ([source respondsToSelector:@selector(addressString)] &&
         [normalized([(id<ClassicPeerAccess>)source addressString]) isEqual:self.address]) || channel==[self.peer channelWithPSM:expected]);
    if (channel && (psm!=expected || !matches)) {
        [self event:@"unrelated_callback" fields:@{@"expected":@(expected),@"reportedPSM":@(psm),@"result":@(result)}];
        return;
    }
    self.pending=0;
    if (self.hostParked) {
        if (matches && !result) {
            self.channels[@(psm)]=channel;
            [self parkHostChannels];
        }
        return;
    }
    self.results[@(expected)]=@(result);
    [self event:@"channel_callback" fields:@{@"requestedPSM":@(expected),@"reportedPSM":@(psm),
        @"frameworkResult":@(result),@"channelObject":@(channel!=nil),@"targetMatched":@(matches),
        @"cid":channel ? @([(id<DirectChannelIdentity>)channel cid]) : @0}];
    if (result!=0 || !channel) {
        [self fail:[NSString stringWithFormat:@"PSM %u 完成码 %ld",expected,(long)result] code:result stage:@"channel_callback" psm:expected];
        return;
    }
    self.channels[@(psm)]=channel;
    if (psm==0x11 && !self.channels[@19]) [self request:0x13];
    [self attachStreams:channel];
    if (self.channels[@17] && self.channels[@19]) {
        self.phase=@"opened"; self.attemptResult=@"控制和中断通道均已交付"; self.deadline=uptime()+8;
    }
    [self updateReady];
}
- (void)attachStreams:(CBL2CAPChannel *)channel {
    NSNumber *key=@(channel.PSM);
    NSInputStream *reader=channel.inputStream;
    NSOutputStream *writer=channel.outputStream;
    if (!reader || !writer) { [self event:@"streams_missing" fields:@{@"psm":key}]; return; }
    self.readers[key]=reader;self.writers[key]=writer;
    for (NSStream *stream in @[reader,writer]) {
        stream.delegate=self;
        [stream scheduleInRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        if (stream.streamStatus==NSStreamStatusNotOpen) [stream open];
    }
}
- (BOOL)ready:(NSNumber *)psm {
    NSOutputStream *s=self.writers[psm];
    return self.channels[psm] && s && (s.streamStatus==NSStreamStatusOpen || s.streamStatus==NSStreamStatusWriting);
}
- (NSObject *)writerSession {return !self.hostParked && self.linkReady && !self.suspended && [self ready:@17] && [self ready:@19] ? self.channels[@19] : nil;}
- (BOOL)writerCaps {return (self.leds & 2)!=0;}
- (NSDictionary *)writerStatus {
    BOOL ready=[self writerSession]!=nil;
    NSMutableDictionary *info=[@{@"backend":@"classic_hid_direct",@"pid":@(getpid()),@"binding":self.bindingHash ?: @"",
        @"control":@([self ready:@17]),@"interrupt":@([self ready:@19]),@"connected":@(ready),
        @"heldControl":@(self.channels[@17]!=nil),@"heldInterrupt":@(self.channels[@19]!=nil),
        @"phase":self.phase?:@"standby",@"pendingPSM":@(self.pending),@"managedRecovery":@YES,
        @"instanceID":self.instanceID?:@"",@"generation":@(self.generation),@"attempts":@(self.attempts),
        @"retryInMs":@(self.retryAt>0 ? MAX(0, (NSInteger)((self.retryAt-uptime())*1000)) : 0),
        @"state":ready?@"ready":@"listening",@"message":ready?@"已配对 iPad 的两个直接通道已可写。":@"等待已配对 iPad 的直接通道。",
        @"inputReports":@(self.sentReports),@"controlWrites":@(self.controlWrites),@"receivedBytes":@(self.incomingBytes)} mutableCopy];
    if (self.attemptAt) info[@"lastReconnect"]=@{@"at":self.attemptAt,@"method":@"CBClassicPeer.openL2CAPChannel",
        @"result":self.attemptResult?:self.phase,@"attempt":@(self.attempts),@"generation":@(self.generation),
        @"outcome":self.outcome?:@"opening",
        @"elapsedMs":@((NSInteger)(self.elapsed*1000)),@"controlResult":self.results[@17]?:NSNull.null,
        @"interruptResult":self.results[@19]?:NSNull.null};
    if (self.lastLoss) info[@"lastDisconnect"]=@{@"at":self.lastLoss,@"reason":self.lossReason?:@""};
    if (self.channels[@17]) info[@"controlCID"]=@([(id<DirectChannelIdentity>)self.channels[@17] cid]);
    if (self.channels[@19]) info[@"interruptCID"]=@([(id<DirectChannelIdentity>)self.channels[@19] cid]);
    return info;
}
- (BOOL)sendWriterReport:(NSData *)data session:(NSObject *)session {
    if (!session || session!=[self writerSession] || !self.writers[@19].hasSpaceAvailable) return NO;
    NSInteger written=[self.writers[@19] write:data.bytes maxLength:data.length];
    if (written!=(NSInteger)data.length) return NO;
    self.sentReports++;
    return YES;
}
- (void)controlled:(const uint8_t *)bytes count:(NSUInteger)n {
    if (!n) return;
    uint8_t reply[2 + UINT8_MAX]={0};size_t length=1;
    unsigned op=bytes[0]>>4,p=bytes[0]&15;
    if (op==1) {if(p==3) self.suspended=YES; if(p==4) self.suspended=NO;return;}
    else if (op==4) {
        length=IPadHIDGetReport(bytes,n,self.leds,reply,sizeof(reply));
        if (!length) return;
    } else if (op==5 && p==2 && n==3 && bytes[1]==1) {self.leds=bytes[2];}
    else if (op==6) {reply[0]=0xa0;reply[1]=1;length=2;}
    else if (op==7) {reply[0]=(p==1?0:3);}
    else reply[0]=3;
    NSOutputStream *out=self.writers[@17];
    if (out.hasSpaceAvailable && [out write:reply maxLength:length]==(NSInteger)length) self.controlWrites++;
}
- (void)stream:(NSStream *)stream handleEvent:(NSStreamEvent)event {
    NSNumber *key=nil;
    for (NSNumber *k in @[@17,@19]) if (stream==self.readers[k] || stream==self.writers[k]) {key=k;break;}
    if (!key) return;
    if (event==NSStreamEventHasBytesAvailable && stream==self.readers[key]) {
        uint8_t packet[1024];NSInteger n=[self.readers[key] read:packet maxLength:sizeof(packet)];
        if (n>0) {self.incomingBytes+=n;
            if (key.intValue==17) [self controlled:packet count:(NSUInteger)n];
            else if(n==3 && packet[0]==0xa2 && packet[1]==1) self.leds=packet[2];}
    }
    if (event==NSStreamEventEndEncountered || event==NSStreamEventErrorOccurred) {
        [self event:@"stream_ended" fields:@{@"psm":key,@"eventCode":@(event),@"streamError":@(stream.streamError.code)}];
        [self lostChannel:key reason:@"HID 数据流已断开"];
    } else if (event==NSStreamEventOpenCompleted || event==NSStreamEventHasSpaceAvailable) {
        [self updateReady];
    }
}

- (void)updateReady {
    if (self.linkReady || ![self.phase isEqual:@"opened"] || ![self ready:@17] || ![self ready:@19]) return;
    self.linkReady=YES; self.generation++; self.retryIndex=0; self.retryAt=0; self.deadline=0;
    self.elapsed=uptime()-self.attemptBegan; self.attemptResult=@"控制和中断输出流均已打开"; self.outcome=@"ready";
    [self event:@"writer_ready" fields:@{@"generation":@(self.generation),@"attempt":@(self.attempts),@"elapsedMs":@(self.elapsed*1000)}];
}

- (void)releaseChannel:(NSNumber *)key {
    for (NSStream *stream in @[self.readers[key]?:NSNull.null,self.writers[key]?:NSNull.null]) {
        if ((id)stream==NSNull.null) continue;
        stream.delegate=nil;
        [stream removeFromRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        [stream close];
    }
    [self.readers removeObjectForKey:key]; [self.writers removeObjectForKey:key]; [self.channels removeObjectForKey:key];
}

- (int)socketForChannel:(NSNumber *)key {
    id channel=self.channels[key];
    Method method=channel ? class_getInstanceMethod([channel class],@selector(socketFD)) : NULL;
    if (!method || strcmp(method_getTypeEncoding(method),"i16@0:8")) return -1;
    int fd=[(id<DirectChannelIdentity>)channel socketFD],type=0;
    socklen_t len=sizeof(type);
    return fd>=3 && getsockopt(fd,SOL_SOCKET,SO_TYPE,&type,&len)==0 ? fd : -1;
}

- (void)scheduleRecovery {
    static const unsigned delays[]={2,5,15,60,300};
    self.deadline=0; self.pending=0; self.aclHandled=YES; self.linkReady=NO; self.suspended=NO;
    self.phase=@"backoff"; self.retryAt=uptime()+delays[MIN(self.retryIndex,4)];
    [self event:@"retry_scheduled" fields:@{@"delaySeconds":@(delays[MIN(self.retryIndex,4)]),@"reason":self.lossReason?:self.attemptResult?:@""}];
}

- (void)lostChannel:(NSNumber *)key reason:(NSString *)reason {
    if (!self.channels[key]) return;
    if (![self.phase isEqual:@"closing"]) { self.lastLoss=wallTime(); self.lossReason=reason; }
    self.phase=@"closing"; self.linkReady=NO; self.nativeLossSeen=YES;
    [self releaseChannel:key];
    if (!self.channels.count) { [self scheduleRecovery]; return; }
    // Once half of a HID session is gone, end just the surviving session endpoint.
    for (NSNumber *other in self.channels.allKeys) {
        int fd=[self socketForChannel:other];
        if (fd>=0) shutdown(fd,SHUT_RDWR);
    }
    self.deadline=uptime()+5;
}

- (void)disconnected:(IOBluetoothUserNotification *)notice device:(IOBluetoothDevice *)device {
    if (device!=self.device && ![normalized(device.addressString) isEqual:self.address]) return;
    void (^process)(void)=^{
        if (!self.channels.count && !self.pending) return;
        self.lastLoss=wallTime(); self.lossReason=@"收到已配对主机的 ACL 断开通知";
        for (NSNumber *key in self.channels.allKeys) [self releaseChannel:key];
        [self scheduleRecovery];
    };
    if (NSThread.isMainThread) process(); else dispatch_async(dispatch_get_main_queue(),process);
}

- (BOOL)hostBondValid {
    return self.device.isPaired && [normalized(self.device.addressString) isEqual:self.address];
}
- (id<IPadDirectTransport>)pairedHostNamed:(NSString *)name address:(NSString *)address logID:(NSString *)logID {
    if (![logID isEqualToString:@"iphone"] && (logID.length != 24 ||
        [logID rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet]].location != NSNotFound)) return nil;
    NSString *wanted=normalized(address);
    if ([wanted isEqual:self.address] || ![self hostBondValid]) return nil;
    for (IOBluetoothDevice *device in [IOBluetoothDevice pairedDevices]) {
        if (!device.isPaired || ![normalized(device.addressString) isEqual:wanted] || ![device.name isEqual:name]) continue;
        DirectSession *other=[DirectSession new];
        other.device=device; other.address=wanted; other.hostParked=YES; other.logID=logID;
        if ([other prepare]) return other;
    }
    return nil;
}
- (BOOL)parkHostChannels {
    self.hostParked=YES; self.linkReady=NO; self.aclHandled=YES; self.deadline=0; self.phase=@"parked";
    // Only close endpoints delivered to this pairing. Never close the controller's ACL.
    for (NSNumber *key in @[@19,@17]) {
        if (!self.channels[key]) continue;
        int fd=[self socketForChannel:key];
        if (fd>=0 && shutdown(fd,SHUT_RDWR)<0 && errno!=ENOTCONN) return NO;
        [self releaseChannel:key];
    }
    return YES;
}
- (BOOL)hostDetached {
    return self.hostParked && !self.pending && self.channels.count==0 &&
        ![self.peer channelWithPSM:0x11] && ![self.peer channelWithPSM:0x13];
}
- (BOOL)resumeHostChannels {
    if (![self hostBondValid] || (self.hostParked && self.pending)) return NO;
    if (self.hostParked) {
        self.hostParked=NO; self.suspended=NO; self.phase=@"standby"; self.retryIndex=0; self.retryAt=0;
    } else if ([self.phase isEqual:@"backoff"] && !self.pending && !self.channels.count) {
        // An input request can wake a parked retry timer without resetting its backoff history.
        self.retryAt=0;
    }
    return YES;
}

- (void)fail:(NSString *)message code:(NSInteger)code stage:(NSString *)stage psm:(UInt16)psm {
    self.attemptResult=message; self.elapsed=uptime()-self.attemptBegan; self.outcome=@"failed";
    [self event:@"attempt_failed" fields:@{@"message":message,@"code":@(code),@"stage":stage,@"psm":@(psm)}];
    for (NSNumber *key in self.channels.allKeys) [self releaseChannel:key];
    [self scheduleRecovery];
}

- (void)checkRecoveryWithListenerAvailable:(BOOL)available occupied:(BOOL)occupied {
    if (!self.peer || self.hostParked) return;
    NSTimeInterval now=uptime();
    if ([self.phase isEqual:@"closing"] || self.linkReady) {
        for (NSNumber *key in self.channels.allKeys) {
            NSStreamStatus st=self.readers[key].streamStatus;
            if (![self.peer channelWithPSM:key.unsignedShortValue] || st==NSStreamStatusError ||
                st==NSStreamStatusAtEnd || st==NSStreamStatusClosed)
                [self lostChannel:key reason:@"框架已移除 HID 通道或输入流已结束"];
        }
    }
    if (self.linkReady) return;
    if ([self.phase isEqual:@"closing"]) {
        if (self.deadline && now>=self.deadline) {
            [self event:@"close_callback_timeout" fields:@{@"observedStreamEnd":@(self.nativeLossSeen)}];
            for (NSNumber *key in self.channels.allKeys) [self releaseChannel:key];
            [self scheduleRecovery];
        }
        return;
    }
    if (self.deadline>0 && now>=self.deadline) { [self fail:@"等待 ACL、PSM 或数据流完成超时" code:ETIMEDOUT stage:@"timeout" psm:self.pending]; return; }
    if ([self.phase isEqual:@"opened"]) { [self updateReady];return; }
    if (!([self.phase isEqual:@"standby"] || [self.phase isEqual:@"backoff"]) || !available || occupied || now<self.retryAt) return;
    self.retryAt=0;self.retryIndex=MIN(self.retryIndex+1,4);[self start];
}

- (void)start {
    if (self.hostParked || ![self hostBondValid]) return;
    self.attempts++;self.attemptBegan=uptime();self.elapsed=0;self.aclHandled=NO;self.nativeLossSeen=NO;
    [self.results removeAllObjects];self.outcome=@"opening";self.attemptAt=wallTime();self.attemptResult=@"已提交 ACL 请求";
    self.phase=@"acl_pending";self.deadline=uptime()+12;
    IOReturn rc=[self.device openConnection:self];
    [self event:@"acl_submitted" fields:@{@"rc":@(rc),@"attempt":@(self.attempts)}];
    if (rc!=0) [self fail:[NSString stringWithFormat:@"ACL 提交错误 %d",rc] code:rc stage:@"acl_submit" psm:0];
}

@end

int main(int argc,const char *argv[]) {
    @autoreleasepool {
        umask(0077);
        IPadWatchApplicationParent();
        if (argc!=2 || strcmp(argv[1],"writer")) return 64;
        NSData *binding=[NSData dataWithContentsOfURL:[runtimeDirectory() URLByAppendingPathComponent:@"peer.json"]];
        NSDictionary *primary=binding ? [NSJSONSerialization JSONObjectWithData:binding options:0 error:NULL] : nil;
        if (![primary isKindOfClass:NSDictionary.class] || ![primary[@"name"] isKindOfClass:NSString.class] ||
            ![primary[@"address"] isKindOfClass:NSString.class]) return 4;
        NSString *name=primary[@"name"], *address=normalized(primary[@"address"]);
        if ([CBManager authorization]!=CBManagerAuthorizationAllowedAlways) return 2;
        for (IOBluetoothDevice *device in [IOBluetoothDevice pairedDevices]) {
            if (![normalized(device.addressString) isEqual:address] || ![name isEqual:device.name] || !device.isPaired) continue;
            DirectSession *session=[DirectSession new];
            session.device=device;
            session.address=address;
            session.bindingHash=[binding base64EncodedStringWithOptions:0];
            if (IPadStartDirectWorker((__bridge void *)session,runtimeDirectory().path.fileSystemRepresentation)) return 4;
            if (![session prepare]) return 4;
            [[NSRunLoop currentRunLoop] run];
            return 0;
        }
        return 4;
    }
}
