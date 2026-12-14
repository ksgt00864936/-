#import <Foundation/Foundation.h>

/* 预览层覆盖注入。
 * 参考版（sy can）里叫 VCamPreviewHijack：抖音的相机预览有一层是
 * AVCaptureVideoPreviewLayer 直接显示相机画面，根本不经过 sample buffer 回调，
 * 所以只改 delegate 那条路会出现"连上了、有数据，但画面还是黑的"。
 * 这里在预览层上盖一个子图层，把收到的帧直接画上去。 */
void SCPreviewHijackStart(void);