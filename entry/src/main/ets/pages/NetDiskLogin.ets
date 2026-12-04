import { router } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { SideNav } from '../components/SideNav';
import { QrView } from '../components/QrView';
import { NetDiskLogin as Store, NetDiskDisk } from '../utils/NetDiskLogin';
import { CloudQrLogin, QrGen } from '../utils/CloudQrLogin';
import { AliQrLogin, AliQrGen } from '../utils/AliQrLogin';
import { BaiduQrLogin, BdQrGen } from '../utils/BaiduQrLogin';
import { DoubanAuth } from '../utils/DoubanAuth';
import { DoubanQrLogin, DbQr } from '../utils/DoubanQrLogin';
import { Qr115Login, Qr115Gen } from '../utils/Qr115Login';
import { QrThunderLogin, QrThunderGen } from '../utils/QrThunderLogin';
import { ECL_L } from '../utils/QrCode';

/**
 * 账号页：扫码登录各家网盘，外加豆瓣。
 *
 * 三种出码方式：
 *   - 夸克 / UC / 阿里 / 豆瓣：接口直接给码的内容，本地画（QrView）
 *   - 百度：服务端给的是二维码图片，只能按图显示
 */

const C_BG: string = '#08090B';
const C_CARD: string = '#0F1015';
const C_LINE: string = '#1A1B22';
const C_ACCENT: string = '#FF8A3D';
const C_TEXT: string = '#E4E4EC';
const C_SUB: string = '#8E8E9A';
const C_DIM: string = '#6E6E7A';

@Entry
@Component
export struct NetDiskLogin {
  @State selected: string = 'quark';
  @State qrText: string = '';
  /** 百度的码是图片不是文本，单独一个字段 */
  @State qrImg: string = '';
  @State tick: string = '点右侧获取二维码';
  @State busy: boolean = false;
  @State errMsg: string = '';
  /** 登录态变了要重画列表，Map 本身不触发刷新，用版本号 */
  @State ver: number = 0;

  private token: string = '';
  private rid: string = '';

  aboutToAppear(): void {
    this.pick(this.firstUnlogged());
  }

  aboutToDisappear(): void {
    CloudQrLogin.stop();
    AliQrLogin.stop();
    BaiduQrLogin.stop();
    DoubanQrLogin.stop();
    Qr115Login.stop();
    QrThunderLogin.stop();
  }

  /** 默认选中第一个没登录的盘，都登录了就选第一个 */
  private firstUnlogged(): string {
    for (const d of Store.DISKS) {
      if (!Store.isLoggedIn(d.key)) {
        return d.key;
      }
    }
    return Store.DISKS[0].key;
  }

  private pick(key: string): void {
    if (this.selected === key && (this.qrText.length > 0 || this.qrImg.length > 0)) {
      return;
    }
    CloudQrLogin.stop();
    AliQrLogin.stop();
    BaiduQrLogin.stop();
    DoubanQrLogin.stop();
    Qr115Login.stop();
    QrThunderLogin.stop();
    this.selected = key;
    this.qrText = '';
    this.qrImg = '';
    this.token = '';
    this.rid = '';
    this.errMsg = '';
    this.tick = this.isOn(key) ? '已登录，可直接使用' : '点下面获取二维码';
  }

  private diskName(key: string): string {
    if (key === 'douban') {
      return '豆瓣';
    }
    const d: NetDiskDisk | null = Store.diskOf(key);
    return d === null ? key : d.name;
  }

  /** 豆瓣不是网盘，登录态在 DoubanAuth 里，单独判 */
  private doubanOn(): boolean {
    return this.ver >= 0 && DoubanAuth.has();
  }

  /** 读登录态并顺带依赖 ver，保证登录成功后列表跟着刷新 */
  private isOn(key: string): boolean {
    if (key === 'douban') {
      return this.doubanOn();
    }
    return this.ver >= 0 && Store.isLoggedIn(key);
  }

  private async startQr(): Promise<void> {
    const key: string = this.selected;
    if (key === 'douban') {
      await this.startDoubanQr();
      return;
    }
    if (key === 'quark' || key === 'uc') {
      await this.startCloudQr(key);
      return;
    }
    if (key === 'ali') {
      await this.startAliQr();
      return;
    }
    if (key === 'baidu') {
      await this.startBaiduQr();
      return;
    }
    if (key === '115') {
      await this.start115Qr();
      return;
    }
    if (key === 'xunlei') {
      await this.startThunderQr();
      return;
    }
    this.errMsg = this.diskName(key) + ' 暂不支持扫码登录';
  }

  private async startCloudQr(key: string): Promise<void> {
    this.busy = true;
    this.errMsg = '';
    this.qrText = '';
    this.tick = '正在获取二维码…';
    const g: QrGen = await CloudQrLogin.generate(key);
    if (!g.ok) {
      this.busy = false;
      this.tick = '';
      this.errMsg = g.err;
      return;
    }
    this.token = g.token;
    this.rid = g.rid;
    this.qrText = g.text;
    this.busy = false;
    const msg: string = await CloudQrLogin.poll(key, g.token, g.rid, (t: string) => {
      this.tick = t;
    });
    this.afterPoll(msg);
  }

  private async startAliQr(): Promise<void> {
    this.busy = true;
    this.errMsg = '';
    this.qrText = '';
    this.tick = '正在获取二维码…';
    const g: AliQrGen = await AliQrLogin.generate();
    if (!g.ok) {
      this.busy = false;
      this.tick = '';
      this.errMsg = g.err;
      return;
    }
    this.qrText = g.text;
    this.busy = false;
    const msg: string = await AliQrLogin.poll(g, (t: string) => {
      this.tick = t;
    });
    this.afterPoll(msg);
  }

  private async startBaiduQr(): Promise<void> {
    this.busy = true;
    this.errMsg = '';
    this.qrImg = '';
    this.qrText = '';
    this.tick = '正在获取二维码…';
    const g: BdQrGen = await BaiduQrLogin.generate();
    if (!g.ok) {
      this.busy = false;
      this.tick = '';
      this.errMsg = g.err;
      return;
    }
    this.qrImg = g.imgUrl;
    this.busy = false;
    const msg: string = await BaiduQrLogin.poll(g, (t: string) => {
      this.tick = t;
    });
    this.afterPoll(msg);
  }

  private async start115Qr(): Promise<void> {
    this.busy = true;
    this.errMsg = '';
    this.qrText = '';
    this.qrImg = '';
    this.tick = '正在获取二维码…';
    const g: Qr115Gen = await Qr115Login.generate();
    if (!g.ok) {
      this.busy = false;
      this.tick = '';
      this.errMsg = g.err;
      return;
    }
    this.qrText = g.text;
    this.busy = false;
    const msg: string = await Qr115Login.poll(g, (t: string) => {
      this.tick = t;
    });
    this.afterPoll(msg);
  }

  private async startThunderQr(): Promise<void> {
    this.busy = true;
    this.errMsg = '';
    this.qrText = '';
    this.qrImg = '';
    this.tick = '正在获取二维码…';
    const g: QrThunderGen = await QrThunderLogin.generate();
    if (!g.ok) {
      this.busy = false;
      this.tick = '';
      this.errMsg = g.err;
      return;
    }
    this.qrText = g.text;
    this.busy = false;
    const msg: string = await QrThunderLogin.poll(g, (t: string) => {
      this.tick = t;
    });
    this.afterPoll(msg);
  }

  private async startDoubanQr(): Promise<void> {
    this.busy = true;
    this.errMsg = '';
    this.qrText = '';
    this.qrImg = '';
    this.tick = '正在获取二维码…';
    const q: DbQr = await DoubanQrLogin.generate();
    if (q.url.length === 0) {
      this.busy = false;
      this.tick = '';
      this.errMsg = '二维码生成失败，检查网络后重试';
      return;
    }
    this.qrText = q.url;
    this.busy = false;
    const ctx = getContext(this) as common.Context;
    const err: string = await DoubanQrLogin.poll(ctx, q, (t: string) => {
      this.tick = t;
    });
    this.afterPoll(err);
  }

  private afterPoll(msg: string): void {
    if (msg.length === 0) {
      this.tick = '登录成功';
      this.qrText = '';
      this.qrImg = '';
      this.ver++;
    } else {
      this.tick = msg;
    }
  }

  private logout(key: string): void {
    if (key === 'douban') {
      DoubanAuth.clear(getContext(this) as common.Context);
    } else {
      Store.clear(key);
    }
    this.ver++;
    if (this.selected === key) {
      this.qrText = '';
      this.qrImg = '';
      this.tick = '已退出登录';
    }
  }

  private hasQr(): boolean {
    return this.qrText.length > 0 || this.qrImg.length > 0;
  }

  // ---------- UI ----------

  @Builder
  diskRow(d: NetDiskDisk) {
    Row({ space: 14 }) {
      Column({ space: 3 }) {
        Text(d.name)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(C_TEXT)
        // ver 必须参与求值：登录态存在 Store 里，不是 @State，
        // 不引用 ver 的话 afterPoll 里 ver++ 重绘不到这一行，会一直显示「未登录」
        Text(this.isOn(d.key) ? '已登录' : '未登录')
          .fontSize(11.5)
          .fontColor(this.isOn(d.key) ? '#7FD88A' : C_DIM)
      }
      .alignItems(HorizontalAlign.Start)

      Blank()

      if (this.isOn(d.key)) {
        Button('退出')
          .height(32)
          .fontSize(12)
          .fontColor('#B9B9C4')
          .backgroundColor('#232530')
          .borderRadius(9)
          .onClick(() => {
            this.logout(d.key);
          })
      } else {
        Button(this.selected === d.key ? '已选中' : '扫码登录')
          .height(32)
          .fontSize(12)
          .fontColor(this.selected === d.key ? '#FFB37A' : '#150A04')
          .backgroundColor(this.selected === d.key ? '#2A1D10' : C_ACCENT)
          .borderRadius(9)
          .onClick(() => {
            this.pick(d.key);
            this.startQr();
          })
      }
    }
    .width('100%')
    .height(58)
    .padding({ left: 16, right: 12 })
    .borderRadius(12)
    .backgroundColor(this.selected === d.key ? '#171208' : C_CARD)
    .border({ width: 1, color: this.selected === d.key ? '#3A2A14' : C_LINE })
    .onClick(() => {
      this.pick(d.key);
    })
  }

  /** 豆瓣不是网盘，但登录方式一样（扫码），就跟网盘摆在一起管 */
  @Builder
  doubanRow() {
    Row({ space: 14 }) {
      Column({ space: 3 }) {
        Text('豆瓣')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(C_TEXT)
        Text(this.doubanOn() ? DoubanAuth.summary() : '可选 · 提高抓取配额')
          .fontSize(11.5)
          .fontColor(this.doubanOn() ? '#7FD88A' : C_DIM)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      if (this.doubanOn()) {
        Button('退出')
          .height(32)
          .fontSize(12)
          .fontColor('#B9B9C4')
          .backgroundColor('#232530')
          .borderRadius(9)
          .onClick(() => {
            this.logout('douban');
          })
      } else {
        Button(this.selected === 'douban' ? '已选中' : '扫码登录')
          .height(32)
          .fontSize(12)
          .fontColor(this.selected === 'douban' ? '#FFB37A' : '#150A04')
          .backgroundColor(this.selected === 'douban' ? '#2A1D10' : C_ACCENT)
          .borderRadius(9)
          .onClick(() => {
            this.pick('douban');
            this.startQr();
          })
      }
    }
    .width('100%')
    .height(58)
    .padding({ left: 16, right: 12 })
    .borderRadius(12)
    .backgroundColor(this.selected === 'douban' ? '#171208' : C_CARD)
    .border({ width: 1, color: this.selected === 'douban' ? '#3A2A14' : C_LINE })
    .onClick(() => {
      this.pick('douban');
    })
  }

  @Builder
  qrPanel() {
    Column({ space: 14 }) {
      Text(this.diskName(this.selected))
        .fontSize(19)
        .fontWeight(FontWeight.Medium)
        .fontColor(C_TEXT)
        .width('100%')

      if (this.qrImg.length > 0) {
        // 百度给的是图片，直接显示；码本身是白底黑块，套个白框保证对比
        Column() {
          Image(this.qrImg)
            .width(250)
            .height(250)
            .objectFit(ImageFit.Contain)
            .interpolation(ImageInterpolation.High)
        }
        .padding(14)
        .borderRadius(14)
        .backgroundColor('#FFFFFF')
      } else if (this.qrText.length > 0) {
        Column() {
          QrView({ content: this.qrText, box: 250, ecl: ECL_L })
        }
        .padding(14)
        .borderRadius(14)
        .backgroundColor('#FFFFFF')
      } else {
        Column() {
          Text(this.tick)
            .fontSize(14)
            .fontColor(C_SUB)
            .textAlign(TextAlign.Center)
        }
        .width(250)
        .height(250)
        .borderRadius(14)
        .backgroundColor('#111218')
        .justifyContent(FlexAlign.Center)
      }

      if (this.hasQr()) {
        Text(this.tick)
          .fontSize(13)
          .fontColor('#FFB37A')
      }

      if (this.errMsg.length > 0) {
        Text(this.errMsg)
          .fontSize(12.5)
          .fontColor('#FF9A9A')
          .textAlign(TextAlign.Center)
          .constraintSize({ maxWidth: 300 })
      }

      // 已经登录的盘不再摆一个「获取二维码」的大按钮，只留一个不显眼的重新登录入口
      if (this.isOn(this.selected)) {
        Button('重新登录')
          .height(40)
          .fontSize(13)
          .fontColor(C_SUB)
          .backgroundColor('#12FFFFFF')
          .borderRadius(11)
          .enabled(!this.busy)
          .onClick(() => {
            this.startQr();
          })
      } else {
        Button(this.hasQr() ? '刷新二维码' : '获取二维码')
          .height(42)
          .fontSize(14)
          .fontColor('#150A04')
          .backgroundColor(C_ACCENT)
          .borderRadius(11)
          .enabled(!this.busy)
          .onClick(() => {
            this.startQr();
          })
      }

      // 二维码上方已经写了「用豆瓣 App 扫一扫」，底部这行对豆瓣是重复的
      if (this.selected !== 'douban') {
        Text('用手机 App 扫码，确认后自动完成登录')
          .fontSize(11.5)
          .fontColor(C_DIM)
      }
    }
    .alignItems(HorizontalAlign.Center)
    .padding({ top: 6 })
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 160,
          colors: [['#1F1A1208', 0.0], ['#0C08090B', 0.45], ['#08090B', 1.0]]
        })

      Row() {
        SideNav({ active: 6 })
        Column() {
          Row({ space: 12 }) {
            Text('‹')
              .fontSize(30)
              .fontColor(C_SUB)
              .width(44)
              .height(44)
              .textAlign(TextAlign.Center)
              .borderRadius(12)
              .backgroundColor('#12FFFFFF')
              .onClick(() => {
                CloudQrLogin.stop();
                AliQrLogin.stop();
                BaiduQrLogin.stop();
                Qr115Login.stop();
                QrThunderLogin.stop();
                router.back();
              })
            Text('账号登录')
              .fontSize(26)
              .fontWeight(FontWeight.Bold)
              .fontColor('#FFFFFF')
            Text('网盘用来播片 · 豆瓣用来取片单和评分')
              .fontSize(12.5)
              .fontColor(C_DIM)
              .margin({ left: 4 })
          }
          .width('100%')
          .height(56)
          .padding({ left: 30, right: 30 })
          .margin({ top: 20, bottom: 10 })

          Row({ space: 26 }) {
            // 左：网盘列表
            Scroll() {
              Column({ space: 10 }) {
                ForEach(Store.DISKS, (d: NetDiskDisk) => {
                  this.diskRow(d)
                }, (d: NetDiskDisk) => d.key)
                this.doubanRow()
                Text('阿里云盘转存的副本放在 TVBoxCache，超过 20GB 自动清掉最早的')
                  .fontSize(11.5)
                  .fontColor(C_DIM)
                  .width('100%')
                  .margin({ top: 4, left: 4 })
              }
              .width('100%')
              .padding({ bottom: 20 })
            }
            .layoutWeight(1)
            .align(Alignment.TopStart)
            .scrollBar(BarState.Off)

            // 右：扫码区
            Column() {
              this.qrPanel()
            }
            .width(340)
            .height('100%')
            .padding({ top: 6, right: 4 })
          }
          .width('100%')
          .layoutWeight(1)
          .padding({ left: 30, right: 30 })
          .alignItems(VerticalAlign.Top)
        }
        .layoutWeight(1)
        .height('100%')
      }
      .width('100%')
      .height('100%')
    }
    .width('100%')
    .height('100%')
    .backgroundColor(C_BG)
  }
}
