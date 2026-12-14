#import "SCHookInstaller.h"
#import "SCFrameStore.h"
#import "SCAudioStore.h"
#import "SCConfig.h"
#import "SCPipeline.h"
#import <objc/runtime.h>

/* ============ 运行时 hook 基础设施（等价 method_exchangeImplementations） ============ */

static IMP SCHook(Class cls, SEL sel, IMP newImp) {
    if (!cls || !sel) return NULL;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        SC_LOG(@"[HOOK] missing -[%@ %@]", NSStringFromClass(cls), NSStringFromSelector(sel));
        return NULL;
    }
    IMP old = method_getImplementation(m);
    class_replaceMethod(cls, sel, newImp, method_getTypeEncoding(m));
    return old;
}

/* ============ 原始 IMP ============ */

typedef void (*SCSetDelegateFn)(id, SEL, id, dispatch_queue_t);
static SCSetDelegateFn origSetVideoDelegate;
static SCSetDelegateFn origSetAudioDelegate;

typedef void (*SCNoArgFn)(id, SEL);
static SCNoArgFn origStartRunning;
static SCNoArgFn origStopRunning;

typedef id (*SCStillFn)(id, SEL, id);
static SCStillFn origStillImage;

typedef void (*SCTapFn)(id, SEL, NSUInteger, AVAudioFrameCount, AVAudioFormat *, id);
static SCTapFn origInstallTap;

/* hook 函数前向声明（定义在文件后部） */
static void SCSetVideoDelegate(id self, SEL _cmd, id delegate, dispatch_queue_t queue);
static void SCSetAudioDelegate(id self, SEL _cmd, id delegate, dispatch_queue_t queue);
static void SCStartRunning(id self, SEL _cmd);
static void SCStopRunning(id self, SEL _cmd);
static id SCStillImage(id self, SEL _cmd, id connection);
static void SCInstallTap(id self, SEL _cmd, NSUInteger bus, AVAudioFrameCount size,
                         AVAudioFormat *format, AVAudioNodeTapBlock block);

@implementation SCHookInstaller {
    BOOL _installed;
}

+ (instancetype)shared {
    static SCHookInstaller *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [SCHookInstaller new]; });
    return inst;
}

- (BOOL)installed { return _installed; }

- (void)install {
    if (_installed) return;
    _installed = YES;

    Class videoOut  = NSClassFromString(@"AVCaptureVideoDataOutput");
    Class audioOut  = NSClassFromString(@"AVCaptureAudioDataOutput");
    Class session   = NSClassFromString(@"AVCaptureSession");
    Class stillOut  = NSClassFromString(@"AVCaptureStillImageOutput");
    Class inputNode = NSClassFromString(@"AVAudioInputNode");
    Class node      = NSClassFromString(@"AVAudioNode");

    origSetVideoDelegate = (SCSetDelegateFn)SCHook(videoOut,
        @selector(setSampleBufferDelegate:queue:), (IMP)SCSetVideoDelegate);
    if (origSetVideoDelegate) SC_LOG(@"[HOOK] VideoHook installed");

    origSetAudioDelegate = (SCSetDelegateFn)SCHook(audioOut,
        @selector(setSampleBufferDelegate:queue:), (IMP)SCSetAudioDelegate);
    if (origSetAudioDelegate) SC_LOG(@"[HOOK] AudioHook installed");

    origStartRunning = (SCNoArgFn)SCHook(session, @selector(startRunning), (IMP)SCStartRunning);
    origStopRunning  = (SCNoArgFn)SCHook(session, @selector(stopRunning),  (IMP)SCStopRunning);
    if (origStartRunning && origStopRunning) SC_LOG(@"[HOOK] SessionHook installed");

    if (stillOut) {
        origStillImage = (SCStillFn)SCHook(stillOut,
            @selector(jpegStillImageNSDataRepresentation:), (IMP)SCStillImage);
        if (origStillImage) SC_LOG(@"[HOOK] StillImageHook installed");
    }

    /* 麦克风：AVAudioNode 上装 tap */
    if (node) {
        Method m = class_getInstanceMethod(node, @selector(installTapOnBus:bufferSize:format:block:));
        if (m) {
            origInstallTap = (SCTapFn)method_getImplementation(m);
            Class target = inputNode ?: node;
            class_replaceMethod(target, @selector(installTapOnBus:bufferSize:format:block:),
                                (IMP)SCInstallTap, method_getTypeEncoding(m));
            SC_LOG(@"[HOOK] MicTapHook installed on %@", NSStringFromClass(target));
        }
    }
}

@end

#pragma mark - Video

@interface SCVideoProxy : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property (nonatomic, weak) id<AVCaptureVideoDataOutputSampleBufferDelegate> originalDelegate;
@property (nonatomic, strong) dispatch_queue_t forwardQueue;
@end

@implementation SCVideoProxy

- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
      fromConnection:(AVCaptureConnection *)connection {
    if ([SCPipeline shared].shouldInject) {
        [[SCFrameStore shared] paintIntoSampleBuffer:sampleBuffer];
    }
    id<AVCaptureVideoDataOutputSampleBufferDelegate> d = self.originalDelegate;
    if (d) {
        dispatch_queue_t q = self.forwardQueue ?: dispatch_get_main_queue();
        /* 异步转发：sample buffer 必须自己持有，否则回调返回后就是野指针 */
        CMSampleBufferRef retained = (CMSampleBufferRef)CFRetain(sampleBuffer);
        AVCaptureOutput *out = output;
        AVCaptureConnection *conn = connection;
        dispatch_async(q, ^{
            [d captureOutput:out didOutputSampleBuffer:retained fromConnection:conn];
            CFRelease(retained);
        });
    }
}

@end

static void SCSetVideoDelegate(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    id target = delegate;
    if (delegate && ![delegate isKindOfClass:[SCVideoProxy class]]) {
        SCVideoProxy *proxy = [SCVideoProxy new];
        proxy.originalDelegate = delegate;
        proxy.forwardQueue = queue;
        target = proxy;
        SC_TRACE(@"[HOOK] video delegate wrapped (%@)", NSStringFromClass([delegate class]));
    }
    if (origSetVideoDelegate) origSetVideoDelegate(self, _cmd, target, queue);
}

#pragma mark - Audio

@interface SCAudioProxy : NSObject <AVCaptureAudioDataOutputSampleBufferDelegate>
@property (nonatomic, weak) id<AVCaptureAudioDataOutputSampleBufferDelegate> originalDelegate;
@property (nonatomic, strong) dispatch_queue_t forwardQueue;
@end

@implementation SCAudioProxy

- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
      fromConnection:(AVCaptureConnection *)connection {
    id<AVCaptureAudioDataOutputSampleBufferDelegate> d = self.originalDelegate;
    if (d) {
        dispatch_queue_t q = self.forwardQueue ?: dispatch_get_main_queue();
        CMSampleBufferRef retained = (CMSampleBufferRef)CFRetain(sampleBuffer);
        AVCaptureOutput *out = output;
        AVCaptureConnection *conn = connection;
        dispatch_async(q, ^{
            [d captureOutput:out didOutputSampleBuffer:retained fromConnection:conn];
            CFRelease(retained);
        });
    }
}

@end

static void SCSetAudioDelegate(id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    id target = delegate;
    if (delegate && ![delegate isKindOfClass:[SCAudioProxy class]]) {
        SCAudioProxy *proxy = [SCAudioProxy new];
        proxy.originalDelegate = delegate;
        proxy.forwardQueue = queue;
        target = proxy;
        SC_TRACE(@"[HOOK] audio delegate wrapped");
    }
    if (origSetAudioDelegate) origSetAudioDelegate(self, _cmd, target, queue);
}

#pragma mark - Session

static void SCStartRunning(id self, SEL _cmd) {
    if (origStartRunning) origStartRunning(self, _cmd);
    [[SCPipeline shared] captureSessionDidStart];
}

static void SCStopRunning(id self, SEL _cmd) {
    [[SCPipeline shared] captureSessionWillStop];
    if (origStopRunning) origStopRunning(self, _cmd);
}

#pragma mark - Still image

/* 快照：有注入帧就用自己的，否则回落原实现 */
static id SCStillImage(id self, SEL _cmd, id connection) {
    SCFrameStore *store = [SCFrameStore shared];
    if ([SCPipeline shared].shouldInject && [store hasFrame]) {
        UIImage *img = [store copyPreviewImage];
        if (img) return UIImageJPEGRepresentation(img, 0.92);
    }
    return origStillImage ? origStillImage(self, _cmd, connection) : nil;
}

#pragma mark - Microphone tap

static void SCInstallTap(id self, SEL _cmd, NSUInteger bus, AVAudioFrameCount size,
                         AVAudioFormat *format, AVAudioNodeTapBlock block) {
    if (!block) return;

    SCPipeline *p = [SCPipeline shared];
    if (!p.shouldInjectAudio || !origInstallTap) {
        if (origInstallTap) origInstallTap(self, _cmd, bus, size, format, block);
        return;
    }

    AVAudioNodeTapBlock wrapped = ^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
        SCAudioStore *store = [SCAudioStore shared];
        [store setActive:YES];
        [store fillBuffer:buffer requestTime:when];
        block(buffer, when);
    };

    origInstallTap(self, _cmd, bus, size, format, wrapped);
    SC_TRACE(@"[HOOK] audio tap installed bus=%lu", (unsigned long)bus);
}
