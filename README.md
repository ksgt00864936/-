# SyCanClone —— 抖音虚拟摄像头重建工程

按 `sy can.dylib` 的架构一比一重建：**纯 objc-runtime hook，不依赖 Cydia Substrate**，因此可以走「全能签」这类签名工具，签名后直接装（iOS 17.x 及以下、无越狱）。

```
sycan-clone/
├─ Makefile                  Theos library 工程（产出 SyCanClone.dylib）
├─ Sources/                  插件本体（22 个文件）
├─ Tools/
│   ├─ vcam_sender.py        PC 端：OBS/摄像头/文件 -> VCU1 -> 数据线 -> 手机
│   └─ inject_dylib.py       把 dylib 注入 IPA（自动加 LC_LOAD_DYLIB）
├─ Server/                   卡密后台（FastAPI + SQLite + ES256 签发）
└─ .github/workflows/build.yml   无 Mac 也能编译（GitHub Actions）
```

---

## 1. 它做什么

| 能力 | 实现 |
|---|---|
| 外部画面进抖音相机 | hook `AVCaptureVideoDataOutput` 的 delegate，把 `CMSampleBuffer` 的像素原地改写 |
| 外部声音进麦克风 | hook `AVAudioInputNode installTapOnBus:`，把 tap 的 buffer 填成外部 PCM |
| 快照 | hook `AVCaptureStillImageOutput jpegStillImageNSDataRepresentation:` |
| 三种源 | USB 直连（VCU1 / 28765）、RTSP 拉流、本地文件与相册 |
| 悬浮面板 | 相册 / 直连 / 内录 / 镜像 / 旋转 / 拉流，与截图一致 |
| 授权 | 卡密激活（ES256 license，可离线 3 天） |

**不改相机、不接管预览层**，只改数据。所以抖音的时序/分辨率/方向全是真实的，兼容性最好，也最不容易被检测。

---

## 2. 编译

### 方式 A：GitHub Actions（无需 Mac）

推到 GitHub，`Actions → build-dylib` 跑完，下载产物 `SyCanClone-dylib`。

### 方式 B：本地 macOS + Theos

```bash
export THEOS=~/theos
make ARCHS=arm64 FINALPACKAGE=1
# 产物：.theos/obj/SyCanClone.dylib
```

> 首次编译大概率会有几处报错（我没法在 Windows 上跑 iOS SDK 编译）。把报错整段贴给我，我直接改。

---

## 3. 注入 + 签名安装（全能签流程）

```bash
# 1) 注入 dylib 到抖音 ipa
python Tools/inject_dylib.py 抖音.ipa SyCanClone.dylib -o 抖音-injected.ipa

# 2) 手机打开「全能签」-> 导入 抖音-injected.ipa -> 签名 -> 安装
```

`inject_dylib.py` 做的事：解包 → 在主二进制的 load command 区追加
`LC_LOAD_DYLIB @executable_path/Frameworks/SyCanClone.dylib` → 把 dylib 放进
`Payload/Aweme.app/Frameworks/` → 重新打包。签名由全能签负责（它会重签整个 bundle）。

已有同名 load command 时会跳过；`--dry-run` 只看不改。

---

## 4. 电脑端（OBS → 数据线 → 手机）

前置：Windows 装 iTunes（提供 usbmuxd）/ macOS 自带；装 ffmpeg；手机用数据线连上并信任。

```bash
# 看设备
python Tools/vcam_sender.py devices

# 看摄像头名（OBS 虚拟摄像头叫 "OBS Virtual Camera"）
python Tools/vcam_sender.py list-cameras

# OBS 开「启动虚拟摄像头」后：
python Tools/vcam_sender.py usb --camera "OBS Virtual Camera" --width 720 --height 1280 --fps 30

# 或者直接推文件（做循环播放测试）
python Tools/vcam_sender.py usb --file demo.mp4
```

链路：`ffmpeg` 编码成 H.264(avcC) → 拆 NAL → `VCU1` 24 字节头 → usbmuxd 隧道 → 手机 `127.0.0.1:28765` → 解码 → 注入相机。

手机端在面板点 **直连**，状态显示「已推送」即生效。

---

## 5. RTSP 模式（局域网推流）

OBS 推 RTSP（mediamtx / rtsp-simple-server）：

```bash
docker run --rm -p 8554:8554 bluenviron/mediamtx
ffmpeg -f dshow -i video="OBS Virtual Camera" -c:v libx264 -preset ultrafast -tune zerolatency \
       -f rtsp rtsp://127.0.0.1:8554/live/obs
```

手机面板点 **拉流**，填 `rtsp://192.168.x.x:8554/live/obs`。

---

## 6. 卡密后台

```bash
cd Server
pip install -r requirements.txt
python server.py genkey          # 生成 license_priv.pem / license_pub.pem
python server.py                 # 监听 :8080
```

把 `genkey` 打印的 base64 公钥填到 `Sources/SCLicense.m` 的 `kSCLicensePublicKeyB64`，
再把 `kSCLicenseBaseURL` 改成你的域名，然后重编 dylib。

发卡 / 查看 / 统计：

```bash
curl -H "x-admin-token: $SYCAN_ADMIN_TOKEN" -H 'content-type: application/json' \
     -d '{"count":10,"plan_days":30,"max_devices":1}' http://127.0.0.1:8080/admin/cards

curl -H "x-admin-token: $SYCAN_ADMIN_TOKEN" http://127.0.0.1:8080/admin/cards?limit=20
curl -H "x-admin-token: $SYCAN_ADMIN_TOKEN" http://127.0.0.1:8080/admin/stats
```

接口：

| 方法 | 路径 | 说明 |
|---|---|---|
| POST | `/api/v1/activate` | 卡密 + 设备指纹 → 下发 license |
| POST | `/api/v1/verify` | 定期复核并续 offline_until |
| POST | `/admin/cards` | 批量发卡 |
| GET | `/admin/cards` | 卡密列表（含已用设备数） |
| GET | `/admin/stats` | 总卡数 / 激活数 / 有效数 |

license 结构：`VCTG1.<b64url(payload)>.<b64url(DER-ES256(payload))>`，客户端用内置公钥
`SecKeyVerifySignature(ECDSASignatureMessageX962SHA256)` 验签，离线宽限 3 天。

生产部署：

```bash
cd Server
export SYCAN_ADMIN_TOKEN=$(openssl rand -hex 24)
docker compose up -d
```

---

## 7. 配置（可直接改，不用面板）

`/var/mobile/Library/Preferences/com.douyin.stream.plist`

```xml
<dict>
  <key>enabled</key>      <true/>
  <key>transport</key>    <integer>0</integer>   <!-- 0 USB / 1 RTSP / 2 文件 / 3 相册 -->
  <key>host</key>         <string>127.0.0.1</string>
  <key>port</key>         <integer>28765</integer>
  <key>path</key>         <string>/live/obs</string>
  <key>localPath</key>    <string>/var/mobile/Media/demo.mp4</string>
  <key>rotation</key>     <integer>0</integer>   <!-- 0/90/180/270 -->
  <key>mirrored</key>     <false/>
  <key>muted</key>        <false/>
</dict>
```

改完发 Darwin 通知热重载（或重进 App）：

```bash
killall -HUP Aweme    # 或面板里重选一次源
```

---

## 8. 调试

```bash
# 手机端日志（需要 usbmuxd + libimobiledevice）
idevicesyslog | grep SYSCAN
```

关注这几行：

- `[HOOK] VideoHook installed` —— hook 装上了
- `[USB] sender connected` —— 电脑连上了
- `[VT] ready 720x1280` —— 解码器起来了
- `[FRAME] source ... epoch=N` —— 有帧进来（epoch 应该一直涨）
- `[PIPE] reload transport=直连` —— 管线切源成功

如果面板显示「已推送」但抖音画面还是相机：
说明抖音没走标准 `AVCaptureVideoDataOutput`，把 syslog 里 `[HOOK]` 附近整段发我。

---

## 9. 已验证 / 未验证

已跑通（本机构建环境实测）：

| 项 | 结果 |
|---|---|
| 卡密后台 `Server/server.py` | 发卡 → 激活 → ES256 验签（`cryptography` 验过）→ 设备上限拦截 → `/verify` → `/stats` 全通过 |
| VCU1 封包 `Tools/test_vcu1.py` | 6 个包按设备端规则回读，magic/ver/type/flags/len/seq/pts 全部匹配 |
| IPA 注入 `Tools/inject_dylib.py` | 合成 IPA 注入后重新解析：`ncmds=2`，`has_dylib=True` |
| ObjC 静态检查 `Tools/lint_objc.py` | 24 个文件，0 问题（括号配平 / import / 占位符） |

没验证（需要真机 + macOS 编译）：

| 项 | 说明 |
|---|---|
| dylib 编译 | 本机无 iOS SDK；推 GitHub Actions 或本地 Theos 出包 |
| 抖音 41.4 实际 hook | 需要 syslog 确认走的是 `AVCaptureVideoDataOutput` |
| 音频注入 | 依赖抖音用 `AVAudioEngine` + `installTapOnBus`；若走 `AudioQueue` 需要补一个 hook |
| PC 端 ffmpeg 链路 | 本机没装 ffmpeg，只验证到封包层 |

---

## 10. 已知限制（v1 故意为之）
1. 不接管抖音预览层：面板/推流是注入画面，抖音自拍预览仍是真实摄像头。
2. RTSP 音频只解首包参数，AAC 多声道未做重采样（常见 48k 立体声够用）。
3. 编码参数写死 baseline / 无 B 帧，避免 VT 在 B 帧重排上出问题。
4. 抖音大版本升级后如出现黑屏，优先怀疑 addOutput 类型变了，先跑 `AVCaptureSession canAddOutput:` 探针。
