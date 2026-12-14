#import "SCPanel.h"
#import "SCConfig.h"
#import "SCPipeline.h"
#import "SCFrameStore.h"
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

/* ==================== 步骤追踪 ====================
 * 面板底部会实时显示"执行到第几步"。点直连后如果闪退，
 * 闪退前最后显示的那一行就是崩在哪一步。
 * 同时用 NSLog 打一份，方便以后取系统日志。 */
static NSString *gSCStep;

void SCStep(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    static NSMutableArray<NSString *> *hist;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ hist = [NSMutableArray array]; });
    [hist addObject:s];
    while (hist.count > 3u) [hist removeObjectAtIndex:0];

    gSCStep = [NSString stringWithFormat:@"步骤：%@", [hist componentsJoinedByString:@" » "]];
    NSLog(@"[SYSCAN][STEP] %@", gSCStep);

    if ([NSThread isMainThread]) {
        [[SCPanel shared] refreshStatusNow];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ [[SCPanel shared] refreshStatusNow]; });
    }
}

/* 关键：悬浮窗口是全屏的，如果不做穿透，会把下面 App 的所有点击都吃掉
 * （抖音的隐私协议"同意"按钮点不动就是这个原因）。
 * 命中测试落在自己身上时返回 nil，触摸就会穿到下一层窗口。 */
@interface SCPassthroughView : UIView
@end

@implementation SCPassthroughView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self) ? nil : v;
}
@end

@interface SCPanel () <PHPickerViewControllerDelegate, UIDocumentPickerDelegate,
                        UIImagePickerControllerDelegate, UINavigationControllerDelegate>
@end

@implementation SCPanel {
    UIWindow *_window;
    NSString *_lastError;
    UIView *_panel;
    UIButton *_bubble;
    UILabel *_titleLabel;
    UILabel *_currentLabel;
    UILabel *_statusLabel;
    UIButton *_albumBtn, *_usbBtn, *_recBtn, *_mirrorBtn, *_rotateBtn, *_pullBtn;
    NSTimer *_statusTimer;
    BOOL _expanded;
    BOOL _installed;
}

+ (instancetype)shared {
    static SCPanel *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [SCPanel new]; });
    return inst;
}

#pragma mark - 安装

- (void)installIfNeeded {
    if (_installed) return;
    _installed = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self buildWindow];
        self->_statusTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                             target:self
                                                           selector:@selector(refreshStatus)
                                                           userInfo:nil
                                                            repeats:YES];
    });
}

- (UIWindow *)hostWindow {
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            if (scene.activationState != UISceneActivationStateForegroundActive) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            UIWindow *w = [[UIWindow alloc] initWithWindowScene:ws];
            return w;
        }
    }
    return [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
}

- (void)buildWindow {
    _window = [self hostWindow];
    _window.frame = [UIScreen mainScreen].bounds;
    _window.windowLevel = UIWindowLevelAlert + 100;
    _window.backgroundColor = [UIColor clearColor];

    /* 用可穿透的容器做根视图：只有小球和面板本身接收点击 */
    UIViewController *vc = [UIViewController new];
    SCPassthroughView *root = [[SCPassthroughView alloc] initWithFrame:[UIScreen mainScreen].bounds];
    root.backgroundColor = [UIColor clearColor];
    vc.view = root;
    vc.view.backgroundColor = [UIColor clearColor];
    _window.rootViewController = vc;
    _window.hidden = NO;

    CGFloat w = 60, x = 16, y = 140;

    _bubble = [[UIButton alloc] initWithFrame:CGRectMake(x, y, w, w)];
    _bubble.backgroundColor = [UIColor colorWithRed:0.2 green:0.8 blue:0.45 alpha:0.9];
    _bubble.layer.cornerRadius = w / 2;
    _bubble.layer.masksToBounds = YES;
    [_bubble setTitle:@"SC" forState:UIControlStateNormal];
    _bubble.titleLabel.font = [UIFont boldSystemFontOfSize:17];
    [_bubble addTarget:self action:@selector(toggleExpanded) forControlEvents:UIControlEventTouchUpInside];
    [_window.rootViewController.view addSubview:_bubble];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [_bubble addGestureRecognizer:pan];

    /* 长按小球：临时隐藏整个悬浮窗 10 秒。
     * 用来验证"点不到同意"到底是不是被悬浮窗挡住了：
     * 隐藏后如果同意能点，就是我们的窗口问题；仍然点不动，就是抖音自己的弹窗要求滑动。 */
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                                                     action:@selector(onLongPress:)];
    [_bubble addGestureRecognizer:lp];

    _panel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 300, 210)];
    _panel.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.97];
    _panel.layer.cornerRadius = 18;
    _panel.layer.shadowColor = [UIColor blackColor].CGColor;
    _panel.layer.shadowOpacity = 0.18;
    _panel.layer.shadowRadius = 12;
    _panel.layer.shadowOffset = CGSizeMake(0, 4);
    _panel.hidden = YES;
    [_window.rootViewController.view addSubview:_panel];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, 12, 150, 20)];
    _titleLabel.text = @"sy can";
    _titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    _titleLabel.textColor = [UIColor darkGrayColor];
    [_panel addSubview:_titleLabel];

    _currentLabel = [[UILabel alloc] initWithFrame:CGRectMake(160, 12, 124, 20)];
    _currentLabel.textAlignment = NSTextAlignmentRight;
    _currentLabel.font = [UIFont systemFontOfSize:12];
    _currentLabel.textColor = [UIColor systemOrangeColor];
    _currentLabel.text = @"当前：待机";
    [_panel addSubview:_currentLabel];

    UIButton *(^make)(CGRect, NSString *, UIColor *) = ^UIButton *(CGRect f, NSString *title, UIColor *bg) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.frame = f;
        [b setTitle:title forState:UIControlStateNormal];
        [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        b.backgroundColor = bg;
        b.layer.cornerRadius = 12;
        b.layer.masksToBounds = YES;
        return b;
    };

    UIColor *green = [UIColor colorWithRed:0.36 green:0.72 blue:0.42 alpha:1];
    UIColor *orange = [UIColor colorWithRed:0.85 green:0.55 blue:0.15 alpha:1];

    _albumBtn = make(CGRectMake(216, 44, 70, 66), @"相册", [UIColor colorWithWhite:0.97 alpha:1]);
    [_albumBtn setTitleColor:[UIColor darkTextColor] forState:UIControlStateNormal];
    _albumBtn.titleLabel.font = [UIFont systemFontOfSize:12];
    [_albumBtn addTarget:self action:@selector(albumTapped) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:_albumBtn];

    _usbBtn = make(CGRectMake(86, 44, 62, 66), @"直连", green);
    [_usbBtn addTarget:self action:@selector(usbTapped) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:_usbBtn];

    _recBtn = make(CGRectMake(156, 44, 62, 66), @"内录", green);
    [_recBtn addTarget:self action:@selector(recTapped) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:_recBtn];

    _mirrorBtn = make(CGRectMake(16, 118, 62, 66), @"镜像", [UIColor colorWithWhite:0.97 alpha:1]);
    [_mirrorBtn setTitleColor:[UIColor darkTextColor] forState:UIControlStateNormal];
    [_mirrorBtn.titleLabel setFont:[UIFont systemFontOfSize:12]];
    [_mirrorBtn addTarget:self action:@selector(mirrorTapped) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:_mirrorBtn];

    _rotateBtn = make(CGRectMake(86, 118, 62, 66), @"旋转", [UIColor colorWithWhite:0.97 alpha:1]);
    [_rotateBtn setTitleColor:[UIColor darkTextColor] forState:UIControlStateNormal];
    [_rotateBtn.titleLabel setFont:[UIFont systemFontOfSize:12]];
    [_rotateBtn addTarget:self action:@selector(rotateTapped) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:_rotateBtn];

    _pullBtn = make(CGRectMake(156, 118, 130, 66), @"拉流", orange);
    [_pullBtn addTarget:self action:@selector(pullTapped) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:_pullBtn];

    _statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, 188, 270, 16)];
    _statusLabel.font = [UIFont systemFontOfSize:11];
    _statusLabel.textColor = [UIColor grayColor];
    _statusLabel.text = [SCPipeline shared].statusLine;
    [_panel addSubview:_statusLabel];

    SC_LOG(@"[PANEL] installed");
}

#pragma mark - 交互

- (void)toggleExpanded {
    _expanded = !_expanded;
    _panel.hidden = !_expanded;
    if (_expanded) {
        CGRect f = _bubble.frame;
        _panel.center = CGPointMake(MIN(MAX(f.origin.x + 150, 160),
                                        [UIScreen mainScreen].bounds.size.width - 160),
                                    f.origin.y + 120);
        [self refreshButtons];
    }
}

- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    _window.hidden = YES;
    SC_LOG(@"[PANEL] window hidden 10s for test");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        self->_window.hidden = NO;
    });
}

- (void)onPan:(UIPanGestureRecognizer *)g {
    UIView *v = g.view;
    CGPoint t = [g translationInView:v.superview];
    v.center = CGPointMake(v.center.x + t.x, v.center.y + t.y);
    [g setTranslation:CGPointZero inView:v.superview];
    if (_expanded) {
        _panel.center = CGPointMake(_panel.center.x + t.x, _panel.center.y + t.y);
    }
}

- (void)refreshButtons {
    SCConfig *c = [SCConfig shared];
    UIColor *green = [UIColor colorWithRed:0.36 green:0.72 blue:0.42 alpha:1];
    UIColor *orange = [UIColor colorWithRed:0.85 green:0.55 blue:0.15 alpha:1];
    UIColor *white = [UIColor colorWithWhite:0.97 alpha:1];

    _usbBtn.backgroundColor = (c.transport == SCTransportUSB) ? green : white;
    _recBtn.backgroundColor = (c.transport == SCTransportFile) ? green : white;
    _pullBtn.backgroundColor = (c.transport == SCTransportRTSP) ? orange : white;
    _mirrorBtn.backgroundColor = c.mirrored ? green : white;
    _rotateBtn.backgroundColor = c.rotation ? green : white;

    [_usbBtn setTitleColor:(c.transport == SCTransportUSB) ? [UIColor whiteColor] : [UIColor darkTextColor] forState:UIControlStateNormal];
    [_recBtn setTitleColor:(c.transport == SCTransportFile) ? [UIColor whiteColor] : [UIColor darkTextColor] forState:UIControlStateNormal];
    [_pullBtn setTitleColor:(c.transport == SCTransportRTSP) ? [UIColor whiteColor] : [UIColor darkTextColor] forState:UIControlStateNormal];

    [_rotateBtn setTitle:[NSString stringWithFormat:@"旋转%ld", (long)c.rotation] forState:UIControlStateNormal];
    [_currentLabel setText:[NSString stringWithFormat:@"当前：%@", [SCPipeline shared].statusLine]];
}

- (void)refreshStatus {
    NSString *line = gSCStep.length ? gSCStep
                   : (_lastError.length ? _lastError : [SCPipeline shared].statusLine);
    _statusLabel.text = line;
    _currentLabel.text = [NSString stringWithFormat:@"当前：%@", line];
}

- (void)refreshStatusNow {
    if (!_statusLabel) return;
    [self refreshStatus];
}

- (void)setTransport:(SCTransport)t {
    SCConfig *c = [SCConfig shared];
    c.transport = t;
    c.enabled = YES;

    _lastError = nil;
    SCStep(@"① 保存配置");
    @try {
        [c save];
        SCStep(@"② 重载管线");
        [[SCPipeline shared] reloadConfig];
        SCStep(@"③ 管线重载完成");
    } @catch (NSException *e) {
        SC_LOG(@"[PANEL] reload exception name=%@ reason=%@", e.name, e.reason);
        _lastError = [NSString stringWithFormat:@"异常：%@", e.reason ?: e.name];
        gSCStep = nil;
    }
    [self refreshButtons];
    [self refreshStatus];
}

- (void)usbTapped  { [self setTransport:SCTransportUSB]; }
- (void)pullTapped {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"拉流地址"
                                                               message:nil
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        SCConfig *c = [SCConfig shared];
        tf.text = [c pullURL] ?: @"rtsp://192.168.1.10:8554/live/obs";
        tf.placeholder = @"rtsp://host:port/live/obs";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *url = ac.textFields.firstObject.text;
        NSURL *u = [NSURL URLWithString:url];
        SCConfig *c = [SCConfig shared];
        if (u.host) {
            c.host = u.host;
            c.port = (uint16_t)(u.port.integerValue ?: 554);
            c.path = u.path.length ? u.path : @"/live/obs";
        }
        [self setTransport:SCTransportRTSP];
    }]];
    [_window.rootViewController presentViewController:ac animated:YES completion:nil];
}

- (void)mirrorTapped {
    SCConfig *c = [SCConfig shared];
    c.mirrored = !c.mirrored;
    [c save];
    [SCFrameStore shared].mirrored = c.mirrored;
    [self refreshButtons];
}

- (void)rotateTapped {
    SCConfig *c = [SCConfig shared];
    c.rotation = (c.rotation + 90) % 360;
    [c save];
    [SCFrameStore shared].rotation = c.rotation;
    [self refreshButtons];
}

- (void)recTapped {
    UIDocumentPickerViewController *dp;
    if (@available(iOS 14.0, *)) {
        dp = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeMovie]];
    } else {
        dp = [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[@"public.movie"]
                                                                     inMode:UIDocumentPickerModeImport];
    }
    dp.delegate = self;
    dp.allowsMultipleSelection = NO;
    [_window.rootViewController presentViewController:dp animated:YES completion:nil];
}

#pragma mark - 相册 / 文件

- (void)albumTapped {
    if (@available(iOS 14.0, *)) {
        PHPickerConfiguration *cfg = [PHPickerConfiguration new];
        cfg.filter = [PHPickerFilter videosFilter];
        cfg.selectionLimit = 1;
        PHPickerViewController *pk = [[PHPickerViewController alloc] initWithConfiguration:cfg];
        pk.delegate = self;
        [_window.rootViewController presentViewController:pk animated:YES completion:nil];
    } else {
        UIImagePickerController *ip = [UIImagePickerController new];
        ip.sourceType = UIImagePickerControllerSourceTypePhotoLibrary;
        ip.mediaTypes = @[@"public.movie"];
        ip.delegate = self;
        [_window.rootViewController presentViewController:ip animated:YES completion:nil];
    }
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    PHPickerResult *r = results.firstObject;
    if (!r) return;
    NSItemProvider *ip = r.itemProvider;
    if (![ip hasItemConformingToTypeIdentifier:UTTypeMovie.identifier]) return;

    [ip loadFileRepresentationForTypeIdentifier:UTTypeMovie.identifier
                              completionHandler:^(NSURL *url, NSError *error) {
        if (!url) { SC_LOG(@"[PANEL] picker error %@", error); return; }
        NSString *dest = [NSTemporaryDirectory() stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"sycan_%lld.%@", (long long)[NSDate date].timeIntervalSince1970,
                           url.pathExtension.length ? url.pathExtension : @"mp4"]];
        NSError *e = nil;
        [[NSFileManager defaultManager] copyItemAtURL:url toURL:[NSURL fileURLWithPath:dest] error:&e];
        if (e) { SC_LOG(@"[PANEL] copy failed %@", e); return; }
        dispatch_async(dispatch_get_main_queue(), ^{
            [[SCPipeline shared] setLocalPath:dest];
            SCConfig *c = [SCConfig shared];
            c.transport = SCTransportAlbum;
            c.enabled = YES;
            [c save];
            [[SCPipeline shared] reloadConfig];
            [self refreshButtons];
        });
    }];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *u = urls.firstObject;
    if (!u) return;
    [u startAccessingSecurityScopedResource];
    NSString *dest = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"sycan_%lld.%@", (long long)[NSDate date].timeIntervalSince1970,
                       u.pathExtension.length ? u.pathExtension : @"mp4"]];
    NSError *e = nil;
    [[NSFileManager defaultManager] copyItemAtURL:u toURL:[NSURL fileURLWithPath:dest] error:&e];
    [u stopAccessingSecurityScopedResource];
    if (e) { SC_LOG(@"[PANEL] import failed %@", e); return; }
    [[SCPipeline shared] setLocalPath:dest];
    SCConfig *c = [SCConfig shared];
    c.transport = SCTransportFile;
    c.enabled = YES;
    [c save];
    [[SCPipeline shared] reloadConfig];
    [self refreshButtons];
}

@end