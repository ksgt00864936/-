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

/* ==================== 自动点掉协议弹窗 ====================
 * 启动后 60 秒内每秒扫描一次所有窗口：
 *   1) 把弹窗里的滚动文本滑到底（有些 App 必须滑到底"同意"才解锁）；
 *   2) 找到标题含"同意"（且不含"不同意"）的控件，直接替用户点下去。
 * 找到就停，不再重复点。
 */
static NSArray<UIView *> *SCAllSubviews(UIView *v) {
    NSMutableArray<UIView *> *out = [NSMutableArray arrayWithObject:v];
    for (UIView *s in v.subviews) [out addObjectsFromArray:SCAllSubviews(s)];
    return out;
}

static NSString *SCControlTitle(UIControl *c) {
    if ([c isKindOfClass:[UIButton class]]) {
        NSString *t = [(UIButton *)c titleForState:UIControlStateNormal];
        if (t.length) return t;
    }
    for (UIView *sub in SCAllSubviews(c)) {
        if ([sub isKindOfClass:[UILabel class]]) {
            NSString *t = [(UILabel *)sub text];
            if (t.length) return t;
        }
    }
    return nil;
}

static BOOL SCAutoAgreeOnce(void) {
    NSMutableArray<UIWindow *> *wins = [NSMutableArray array];
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        [wins addObjectsFromArray:((UIWindowScene *)scene).windows];
    }
    [wins addObjectsFromArray:[UIApplication sharedApplication].windows];

    for (UIWindow *w in wins) {
        if (w.hidden || w.alpha < 0.01) continue;
        NSArray<UIView *> *views = SCAllSubviews(w);

        /* 1) 先把滚动视图推到最底 */
        for (UIView *v in views) {
            if (![v isKindOfClass:[UIScrollView class]]) continue;
            UIScrollView *sv = (UIScrollView *)v;
            CGFloat maxY = MAX(0, sv.contentSize.height - sv.bounds.size.height);
            if (sv.contentOffset.y + 1 < maxY) {
                [sv setContentOffset:CGPointMake(sv.contentOffset.x, maxY) animated:NO];
            }
        }

        /* 2) 找"同意"控件并点它 */
        for (UIView *v in views) {
            if (![v isKindOfClass:[UIControl class]]) continue;
            UIControl *c = (UIControl *)v;
            if (!c.enabled || c.hidden) continue;
            NSString *title = SCControlTitle(c);
            if (!title.length) continue;
            if ([title containsString:@"不同意"]) continue;
            if (![title containsString:@"同意"]) continue;
            SC_LOG(@"[AUTOAGREE] tap %@", title);
            [c sendActionsForControlEvents:UIControlEventTouchUpInside];
            SCStep(@"已自动点掉协议弹窗");
            return YES;
        }
    }
    return NO;
}

void SCAutoAgreeStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        /* 每 5 秒扫一次，共 12 次（1 分钟）。不每秒扫，省电也不干扰 App。 */
        for (int i = 1; i <= 12; i++) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (SCAutoAgreeOnce()) SC_LOG(@"[AUTOAGREE] ok");
            });
        }
        SC_LOG(@"[AUTOAGREE] watcher started (every 5s)");
    });
}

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
    UIButton *_albumBtn, *_usbBtn, *_recBtn, *_mirrorBtn, *_rotateBtn, *_pullBtn, *_muteBtn;
    UIButton *_restoreBtn, *_previewBtn;
    UIView *_previewCard;
    UIImageView *_previewImage;
    UILabel *_previewHint;
    NSTimer *_previewTimer;
    int _installTries;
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

/* 参考版的 setupWhenReady / onBecomeActive：等 App 真正有前台 scene 再挂窗口，
 * 否则早期创建出来的 window 不显示（以前固定 1.5 秒，冷启动慢的时候会挂不上）。 */
- (BOOL)hasActiveScene {
    if (@available(iOS 13.0, *)) {
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if (![s isKindOfClass:[UIWindowScene class]]) continue;
            if (s.activationState == UISceneActivationStateForegroundActive) return YES;
        }
        return NO;
    }
    return YES;
}

- (void)installIfNeeded {
    if (_installed) return;
    if (![self hasActiveScene] && _installTries < 60) {
        _installTries++;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [self installIfNeeded]; });
        return;
    }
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
    /* 关键：窗口不再是全屏，只占"小球 + 展开后的面板"这么大一块。
     * 全屏透明窗口即使做命中穿透，也容易和 App 自己的弹窗抢点击；
     * 窗口物理上只有一小块，窗口外的点击系统根本不会给到我们。 */
    _window.frame = CGRectMake(16, 140, 60, 60);
    _window.windowLevel = UIWindowLevelAlert + 100;
    _window.backgroundColor = [UIColor clearColor];

    UIViewController *vc = [UIViewController new];
    SCPassthroughView *root = [[SCPassthroughView alloc] initWithFrame:CGRectMake(0, 0, 60, 60)];
    root.backgroundColor = [UIColor clearColor];
    vc.view = root;
    vc.view.backgroundColor = [UIColor clearColor];
    _window.rootViewController = vc;
    _window.hidden = NO;

    CGFloat w = 60;

    _bubble = [[UIButton alloc] initWithFrame:CGRectMake(0, 0, w, w)];
    _bubble.backgroundColor = [UIColor colorWithRed:0.2 green:0.8 blue:0.45 alpha:0.9];
    _bubble.layer.cornerRadius = w / 2;
    _bubble.layer.masksToBounds = YES;
    [_bubble setTitle:@"SC" forState:UIControlStateNormal];
    _bubble.titleLabel.font = [UIFont boldSystemFontOfSize:17];
    [_bubble addTarget:self action:@selector(toggleExpanded) forControlEvents:UIControlEventTouchUpInside];
    [_window.rootViewController.view addSubview:_bubble];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [_bubble addGestureRecognizer:pan];

    /* 长按小球：临时隐藏整个悬浮窗 10 秒（应急，也用来验证是不是我们的窗口挡了点击） */
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                                                     action:@selector(onLongPress:)];
    [_bubble addGestureRecognizer:lp];

    _panel = [[UIView alloc] initWithFrame:CGRectMake(0, 66, 300, 268)];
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

    _muteBtn = make(CGRectMake(16, 44, 62, 66), @"静音", [UIColor colorWithWhite:0.97 alpha:1]);
    [_muteBtn setTitleColor:[UIColor darkTextColor] forState:UIControlStateNormal];
    [_muteBtn.titleLabel setFont:[UIFont systemFontOfSize:12]];
    [_muteBtn addTarget:self action:@selector(muteTapped) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:_muteBtn];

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

    _statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, 238, 270, 16)];
    _statusLabel.font = [UIFont systemFontOfSize:11];
    _statusLabel.textColor = [UIColor grayColor];
    _statusLabel.text = [SCPipeline shared].detailLine;
    [_panel addSubview:_statusLabel];

    /* ---- 第三行：恢复 / 预览（对应参考版的 restoreTapped / detectTapped） ---- */
    _restoreBtn = make(CGRectMake(16, 192, 120, 38), @"恢复", [UIColor colorWithWhite:0.97 alpha:1]);
    [_restoreBtn setTitleColor:[UIColor darkTextColor] forState:UIControlStateNormal];
    [_restoreBtn.titleLabel setFont:[UIFont systemFontOfSize:12]];
    [_restoreBtn addTarget:self action:@selector(restoreTapped) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:_restoreBtn];

    _previewBtn = make(CGRectMake(146, 192, 138, 38), @"片源预览", [UIColor colorWithWhite:0.97 alpha:1]);
    [_previewBtn setTitleColor:[UIColor darkTextColor] forState:UIControlStateNormal];
    [_previewBtn.titleLabel setFont:[UIFont systemFontOfSize:12]];
    [_previewBtn addTarget:self action:@selector(previewTapped) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:_previewBtn];

    [self buildPreviewCard];

    SC_LOG(@"[PANEL] installed");
}

#pragma mark - 片源预览（对应参考版 detectTapped / 片源预览）

- (void)buildPreviewCard {
    _previewCard = [[UIView alloc] initWithFrame:CGRectMake(0, 66, 300, 268)];
    _previewCard.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.97];
    _previewCard.layer.cornerRadius = 18;
    _previewCard.layer.shadowColor = [UIColor blackColor].CGColor;
    _previewCard.layer.shadowOpacity = 0.18;
    _previewCard.layer.shadowRadius = 12;
    _previewCard.layer.shadowOffset = CGSizeMake(0, 4);
    _previewCard.hidden = YES;
    [_window.rootViewController.view addSubview:_previewCard];

    _previewImage = [[UIImageView alloc] initWithFrame:CGRectMake(12, 12, 276, 176)];
    _previewImage.contentMode = UIViewContentModeScaleAspectFit;
    _previewImage.backgroundColor = [UIColor blackColor];
    _previewImage.layer.cornerRadius = 12;
    _previewImage.layer.masksToBounds = YES;
    [_previewCard addSubview:_previewImage];

    _previewHint = [[UILabel alloc] initWithFrame:CGRectMake(16, 194, 268, 18)];
    _previewHint.font = [UIFont systemFontOfSize:12];
    _previewHint.textColor = [UIColor grayColor];
    _previewHint.text = @"等待画面";
    [_previewCard addSubview:_previewHint];

    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    cancel.frame = CGRectMake(16, 218, 130, 38);
    [cancel setTitle:@"取消" forState:UIControlStateNormal];
    cancel.backgroundColor = [UIColor colorWithWhite:0.94 alpha:1];
    [cancel setTitleColor:[UIColor darkTextColor] forState:UIControlStateNormal];
    cancel.layer.cornerRadius = 12;
    [cancel.titleLabel setFont:[UIFont systemFontOfSize:13]];
    [cancel addTarget:self action:@selector(previewDismiss) forControlEvents:UIControlEventTouchUpInside];
    [_previewCard addSubview:cancel];

    UIButton *play = [UIButton buttonWithType:UIButtonTypeSystem];
    play.frame = CGRectMake(154, 218, 130, 38);
    [play setTitle:@"播放" forState:UIControlStateNormal];
    play.backgroundColor = [UIColor colorWithRed:0.36 green:0.72 blue:0.42 alpha:1];
    [play setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    play.layer.cornerRadius = 12;
    [play.titleLabel setFont:[UIFont systemFontOfSize:13 weight:UIFontWeightSemibold]];
    [play addTarget:self action:@selector(previewDismiss) forControlEvents:UIControlEventTouchUpInside];
    [_previewCard addSubview:play];
}

- (void)previewTapped {
    _expanded = YES;
    [self applyLayout];
    _panel.hidden = YES;
    _previewCard.frame = CGRectMake(0, 66, 300, 268);
    _previewCard.hidden = NO;
    [self refreshPreview];
    [_previewTimer invalidate];
    __weak typeof(self) weakSelf = self;
    _previewTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) {
        [weakSelf refreshPreview];
    }];
}

- (void)refreshPreview {
    UIImage *img = [[SCFrameStore shared] copyPreviewImage];
    _previewImage.image = img;
    if (img) {
        _previewHint.text = @"画面正常，确认后点播放";
    } else {
        _previewHint.text = ([SCPipeline shared].shouldInject ? @"等待画面…" : @"请先选片源");
    }
}

- (void)previewDismiss {
    [_previewTimer invalidate];
    _previewTimer = nil;
    _previewCard.hidden = YES;
    _panel.hidden = NO;
    [self refreshButtons];
}

/* 参考版的「恢复」：停掉注入，切回原相机 */
- (void)restoreTapped {
    SCConfig *c = [SCConfig shared];
    c.enabled = NO;
    [c save];
    _lastError = nil;
    [[SCPipeline shared] reloadConfig];
    SCStep(@"已切回原相机");
    [self refreshButtons];
    [self refreshStatus];
}

#pragma mark - 交互

- (CGRect)clampedRect:(CGRect)r inScreen:(CGRect)screen {
    if (r.size.width > screen.size.width) r.size.width = screen.size.width;
    if (r.size.height > screen.size.height) r.size.height = screen.size.height;
    if (r.origin.x < 0) r.origin.x = 0;
    if (r.origin.y < 0) r.origin.y = 0;
    if (CGRectGetMaxX(r) > screen.size.width) r.origin.x = screen.size.width - r.size.width;
    if (CGRectGetMaxY(r) > screen.size.height) r.origin.y = screen.size.height - r.size.height;
    return r;
}

/* 按"收起/展开"调整窗口大小，窗口只覆盖小球和面板本身 */
- (void)applyLayout {
    CGRect screen = [UIScreen mainScreen].bounds;
    CGFloat bw = 60, pw = 300, ph = 268, gap = 6;
    CGFloat cw = _expanded ? MAX(pw, bw) : bw;
    CGFloat ch = _expanded ? (bw + gap + ph) : bw;

    CGRect f = _window.frame;
    f.size = CGSizeMake(cw, ch);
    f = [self clampedRect:f inScreen:screen];
    _window.frame = f;
    _window.rootViewController.view.frame = CGRectMake(0, 0, cw, ch);

    _bubble.frame = CGRectMake(0, 0, bw, bw);
    _panel.frame = CGRectMake(0, bw + gap, pw, ph);
    _panel.hidden = !_expanded || (_previewCard && !_previewCard.hidden);
    if (_previewCard) _previewCard.frame = CGRectMake(0, bw + gap, pw, ph);
    if (_previewCard && !_previewCard.hidden) _previewCard.hidden = !_expanded;
}

- (void)toggleExpanded {
    _expanded = !_expanded;
    [self applyLayout];
    if (_expanded) [self refreshButtons];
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
    CGPoint t = [g translationInView:_window];
    CGRect f = _window.frame;
    f.origin.x += t.x;
    f.origin.y += t.y;
    _window.frame = f;
    [g setTranslation:CGPointZero inView:_window];
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        _window.frame = [self clampedRect:_window.frame inScreen:[UIScreen mainScreen].bounds];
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
    _muteBtn.backgroundColor = c.muted ? orange : white;
    [_muteBtn setTitle:(c.muted ? @"已静音" : @"静音") forState:UIControlStateNormal];
    [_muteBtn setTitleColor:(c.muted ? [UIColor whiteColor] : [UIColor darkTextColor])
                   forState:UIControlStateNormal];

    [_usbBtn setTitleColor:(c.transport == SCTransportUSB) ? [UIColor whiteColor] : [UIColor darkTextColor] forState:UIControlStateNormal];
    [_recBtn setTitleColor:(c.transport == SCTransportFile) ? [UIColor whiteColor] : [UIColor darkTextColor] forState:UIControlStateNormal];
    [_pullBtn setTitleColor:(c.transport == SCTransportRTSP) ? [UIColor whiteColor] : [UIColor darkTextColor] forState:UIControlStateNormal];

    [_rotateBtn setTitle:[NSString stringWithFormat:@"旋转%ld", (long)c.rotation] forState:UIControlStateNormal];
    /* 参考版的叫法：正在播本地视频时显示"内录开" */
    [_recBtn setTitle:((c.transport == SCTransportFile && c.enabled) ? @"内录开" : @"内录")
             forState:UIControlStateNormal];
    [_currentLabel setText:[NSString stringWithFormat:@"当前：%@", [SCPipeline shared].statusLine]];
}

- (void)refreshStatus {
    /* 右上角：只显示"当前：直连/待机/视频播放中"这类状态词；
     * 底部：显示执行到第几步或错误详情。参考版也是这个分工。 */
    NSString *line = gSCStep.length ? gSCStep
                   : (_lastError.length ? _lastError : [SCPipeline shared].detailLine);
    _statusLabel.text = line;
    _currentLabel.text = [NSString stringWithFormat:@"当前：%@", [SCPipeline shared].statusLine];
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

/* 我们的窗口现在只有 60×60，弹窗/相册选择器必须挂在 App 自己的窗口上，
 * 否则会被裁在这块小窗口里显示不全、也点不了。 */
- (UIViewController *)presenter {
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) {
            if (w == _window || w.hidden) continue;
            if (!w.isKeyWindow) continue;
            UIViewController *vc = w.rootViewController;
            while (vc.presentedViewController) vc = vc.presentedViewController;
            if (vc) return vc;
        }
    }
    return _window.rootViewController;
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
    [[self presenter] presentViewController:ac animated:YES completion:nil];
}

- (void)mirrorTapped {
    SCConfig *c = [SCConfig shared];
    c.mirrored = !c.mirrored;
    [c save];
    [SCFrameStore shared].mirrored = c.mirrored;
    [self refreshButtons];
}

/* 参考版面板的「静音」：一键关掉注入的音频（保留画面） */
- (void)muteTapped {
    SCConfig *c = [SCConfig shared];
    c.muted = !c.muted;
    [c save];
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
    [[self presenter] presentViewController:dp animated:YES completion:nil];
}

#pragma mark - 相册 / 文件

- (void)albumTapped {
    if (@available(iOS 14.0, *)) {
        PHPickerConfiguration *cfg = [PHPickerConfiguration new];
        cfg.filter = [PHPickerFilter videosFilter];
        cfg.selectionLimit = 1;
        PHPickerViewController *pk = [[PHPickerViewController alloc] initWithConfiguration:cfg];
        pk.delegate = self;
        [[self presenter] presentViewController:pk animated:YES completion:nil];
    } else {
        UIImagePickerController *ip = [UIImagePickerController new];
        ip.sourceType = UIImagePickerControllerSourceTypePhotoLibrary;
        ip.mediaTypes = @[@"public.movie"];
        ip.delegate = self;
        [[self presenter] presentViewController:ip animated:YES completion:nil];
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