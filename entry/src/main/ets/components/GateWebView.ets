import { webview } from '@kit.ArkWeb';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { gateWeb } from '../utils/GateWeb';
import { PRESS_OPACITY } from '../utils/UiFx';

/** 网络层排查：hdc shell hilog | grep TVBOX_GATE */
function gateNet(msg: string): void {
  hilog.info(0x0000, 'TVBOX_GATE', '%{public}s', msg);
}

let cachedUA: string = '';

/**
 * 验证窗口的 UA。
 *
 * 关键：Chrome 版本号必须取自内核自己的默认 UA，不能随便写个 140。
 * Turnstile 会比对「UA 声称的版本」与「实际具备的 API」，两者不一致就直接
 * 判定为伪装环境，验证永远转圈。所以这里只把平台串换成桌面 Windows，
 * 版本号保持内核真实值。
 */
function browserUA(): string {
  if (cachedUA.length > 0) {
    return cachedUA;
  }
  let def: string = '';
  try {
    def = webview.WebviewController.getDefaultUserAgent();
  } catch (e) {
    def = '';
  }
  const m: RegExpExecArray | null = /Chrome\/([\d.]+)/.exec(def);
  const ver: string = (m !== null && m.length > 1) ? m[1] : '114.0.0.0';
  cachedUA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
    '(KHTML, like Gecko) Chrome/' + ver + ' Safari/537.36';
  gateNet('ua def=' + def.slice(0, 90) + ' use=' + ver);
  return cachedUA;
}

/**
 * 站点人机验证用的浏览器。
 *
 * 平时是页面上一个看不见的 2×2 小块（和 SniffWeb 一样，ArkWeb 没有真正的 headless，
 * 必须有 Web 组件挂在页面上 controller 才有东西可操作）。当站点弹出 Turnstile 挑战、
 * 无感模式过不去时，由 GateWeb 通知这里展开成全屏，让用户点一下。
 *
 * 为什么平时也要保持全屏尺寸：Turnstile 的控件要占地方，2×2 的小盒子会让它
 * 渲染失败；只把透明度压到 0.01、并且不吃点击，用户看不见也点不到。
 */
@Component
export struct GateWebView {
  /** 是否展开给用户点验证 */
  @Prop visible: boolean = false;
  /** 用户放弃 */
  onCancel: () => void = () => {
  };
  private ctl: webview.WebviewController = new webview.WebviewController();

  aboutToAppear(): void {
    gateWeb.mount(this.ctl);
  }

  aboutToDisappear(): void {
    gateWeb.unmountIf(this.ctl);
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      Web({ src: 'about:blank', controller: this.ctl })
        .userAgent(browserUA())
        .javaScriptAccess(true)
        .domStorageAccess(true)
        .databaseAccess(true)
        .mixedMode(MixedMode.All)
        .cacheMode(CacheMode.Online)
        .mediaPlayGestureAccess(false)
        .horizontalScrollBarAccess(false)
        .verticalScrollBarAccess(false)
        .width('100%')
        .height('100%')
        .onControllerAttached(() => {
          // ArkWeb 自带广告拦截，会把 Turnstile iframe 里的元素当广告隐藏，
          // 表现就是控件一直转圈不响应。这个窗口只跑验证，直接关掉。
          try {
            this.ctl.enableAdsBlock(false);
            gateNet('adsblock off');
          } catch (e) {
            gateNet('adsblock off fail ' + (e as Error).message);
          }
          gateWeb.markAttached(this.ctl);
        })
        .onErrorReceive((e) => {
          if (e && e.request && e.error) {
            gateNet('err ' + e.error.getErrorCode() + ' ' + e.error.getErrorInfo() +
              ' ' + e.request.getRequestUrl().slice(0, 100));
          }
        })
        .onHttpErrorReceive((e) => {
          if (e && e.request && e.response) {
            gateNet('http ' + e.response.getResponseCode() + ' ' +
              e.request.getRequestUrl().slice(0, 100));
          }
        })
        .onSslErrorEventReceive((e) => {
          // challenges.cloudflare.com 的证书链在部分设备上校验不通过，
          // 会导致 iframe 直接白掉。这里只放行验证窗口自己的请求。
          gateNet('ssl err ' + e.error);
          e.handler.handleConfirm();
        })
      if (this.visible) {
        Row() {
          Column({ space: 3 }) {
            Text('请在下面完成人机验证')
              .fontSize(16)
              .fontColor('#EDEDF2')
            Text('验证通过后会自动继续获取片源')
              .fontSize(12)
              .fontColor('#9A9AA6')
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          Text('取消')
            .fontSize(14)
            .fontColor('#EDEDF2')
            .height(40)
            .padding({ left: 20, right: 20 })
            .borderRadius(20)
            .backgroundColor('#22FFFFFF')
            .border({ width: 1, color: '#2AFFFFFF' })
            .focusable(true)
            .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
            .onClick(() => {
              gateWeb.cancel();
              this.onCancel();
            })
        }
        .width('100%')
        .padding({ left: 40, right: 40, top: 18, bottom: 18 })
        .backgroundColor('#F00B0C10')
      }
    }
    // 平时留一块 360×280 的「隐形」区域而不是 2×2：Turnstile 的控件要真的占地方，
    // 塞进 2×2 的小盒子会渲染失败，之后想展开也救不回来。
    .width(this.visible ? '100%' : 360)
    .height(this.visible ? '100%' : 280)
    .opacity(this.visible ? 1 : 0.01)
    .backgroundColor(this.visible ? '#08090B' : Color.Transparent)
    // 平时挪到屏幕左侧之外，不能留在 (0,0)：
    // 它必须保有 360×280 的真实尺寸（缩成 2×2 会让 Turnstile 控件渲染失败），
    // 而 360×280 摆在左上角正好压住详情页的「返回」按钮，用户就点不动返回。
    .position({ x: this.visible ? 0 : -1200, y: 0 })
    // HitTestMode.None 只让自身不响应，子节点（内层 Web）照收触摸，挡不住；
    // BLOCK_DESCENDANTS 才是「自身与所有子节点都不参与命中测试」。
    .hitTestBehavior(this.visible ? HitTestMode.Default : HitTestMode.BLOCK_DESCENDANTS)
    .focusable(false)
  }
}
