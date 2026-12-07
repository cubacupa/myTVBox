import { router } from '@kit.ArkUI';
import { PRESS_OPACITY } from '../utils/UiFx';

/**
 * 侧边导航（88px 极窄玻璃栏）。
 *
 * active：0 首页 / 1 点播 / 2 直播 / 3 电台 / 4 收藏 / 5 记录 / 6 设置 / 7 关于 / 8 番剧
 * （渲染顺序是 首页/点播/番剧/收藏/记录/直播/电台，编号保持上面这套不动，
 *   番剧排最后加进来是为了不动各页已经传进来的 active 值）
 *
 * 前六项是「去哪听/看」，设置和关于是配置类的东西，用 Blank 压到栏底，
 * 八项平铺会把 720 的高度吃满，分成两组后一眼就能分出主次。
 *
 * 每个导航项是「图标在上、名字在下」的竖排胶囊，两者都在橙色胶囊里面：
 * 只给图标的话第一次用猜不出是什么，电视上又没有顶栏可参照。
 * 项做矮（44）而不是早先的 52+小字，八项才塞得进 720，最底下的「关于」不会被切。
 */
@Component
export struct SideNav {
  @Prop active: number = 0;
  @State navFocus: number = -1;
  @State navHover: number = -1;
  /** 橙色胶囊的 y（相对 nav 栏顶部）。跨页用 AppStorage 记住旧位置，切页时从旧位滑到新位 */
  @State capY: number = -1;
  /** nav 根组件、active 项各自的窗口 y，相减得胶囊在栏内的位置 */
  private navTopY: number = -1;
  private activeGlobalY: number = -1;
  /** 当前页是否已经滑过一次 */
  private capInited: boolean = false;
  /** 首页用于自己吞掉点击（当前页不重复跳转） */
  onHome: () => void = () => {};

  aboutToAppear(): void {
    const saved: number | undefined = AppStorage.get<number>('navCapY');
    this.capY = (saved !== undefined && saved >= 0) ? saved : -1;
    this.navTopY = -1;
    this.activeGlobalY = -1;
    this.capInited = false;
  }

  /**
   * nav 根与 active 项都测到 y 后才定位胶囊。首帧先落在上一页的旧位置，
   * 再动画滑过来——不是直接闪到新位置。两个测量谁先到都要等另一个。
   */
  private resolveCap(): void {
    if (this.capInited || this.navTopY < 0 || this.activeGlobalY < 0) {
      return;
    }
    this.capInited = true;
    const y: number = this.activeGlobalY - this.navTopY;
    const oldY: number | undefined = AppStorage.get<number>('navCapY');
    if (oldY !== undefined && oldY >= 0 && Math.abs(oldY - y) > 1) {
      animateTo({ duration: 260, curve: Curve.EaseOut }, () => {
        this.capY = y;
      });
    } else {
      this.capY = y;
    }
    AppStorage.setOrCreate<number>('navCapY', y);
  }

  private go(i: number): void {
    if (i === this.active) {
      return;
    }
    let url: string = '';
    if (i === 0) {
      url = 'pages/Home';
    } else if (i === 1) {
      url = 'pages/Index';
    } else if (i === 2) {
      url = 'pages/Live';
    } else if (i === 3) {
      url = 'pages/Radio';
    } else if (i === 4) {
      url = 'pages/My';
    } else if (i === 5) {
      url = 'pages/History';
    } else if (i === 6) {
      url = 'pages/Settings';
    } else if (i === 8) {
      url = 'pages/Bangumi';
    } else {
      url = 'pages/About';
    }
    router.replaceUrl({ url: url }).catch(() => {});
  }

  private labelOf(i: number): string {
    if (i === 0) {
      return '首页';
    }
    if (i === 1) {
      return '点播';
    }
    if (i === 2) {
      return '直播';
    }
    if (i === 3) {
      return '电台';
    }
    if (i === 4) {
      return '收藏';
    }
    if (i === 5) {
      return '记录';
    }
    if (i === 6) {
      return '设置';
    }
    if (i === 8) {
      return '番剧';
    }
    return '关于';
  }

  /** 用系统符号字体图标：矢量、随字号清晰，不用手工 Path */
  private symOf(i: number): Resource {
    if (i === 0) {
      return $r('sys.symbol.house_fill');
    }
    if (i === 1) {
      return $r('sys.symbol.play_square_stack_fill');
    }
    if (i === 2) {
      return $r('sys.symbol.dot_radiowaves_left_and_right');
    }
    if (i === 3) {
      // 收音机：系统符号里就叫 radio
      return $r('sys.symbol.radio');
    }
    if (i === 4) {
      return $r('sys.symbol.bookmark_fill');
    }
    if (i === 5) {
      return $r('sys.symbol.clock_fill');
    }
    if (i === 6) {
      return $r('sys.symbol.gearshape_fill');
    }
    if (i === 8) {
      // 周历：系统符号里的日历
      return $r('sys.symbol.calendar_fill');
    }
    return $r('sys.symbol.info_circle_fill');
  }

  private on(i: number): boolean {
    return this.navFocus === i || this.navHover === i;
  }

  @Builder
  item(i: number) {
    Column({ space: 2 }) {
      SymbolGlyph(this.symOf(i))
        .fontSize(19)
        .fontColor([(this.on(i) || this.active === i) ? '#150A04' : '#9A9AA5'])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .width(20)
        .height(20)
      Text(this.labelOf(i))
        .fontSize(10)
        .fontWeight(this.active === i ? FontWeight.Bold : FontWeight.Normal)
        .fontColor(this.active === i ? '#150A04'
          : (this.on(i) ? '#E4E4EC' : '#6E6E7A'))
        .maxLines(1)
    }
    .width(74)
    .height(44)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .borderRadius(12)
    // 橙色胶囊已提成浮层滑动，这里只留焦点/悬停的浅底；active 的底交给浮层
    .backgroundColor(this.on(i) && this.active !== i ? '#1FFFFFFF' : Color.Transparent)
    .shadow({
      radius: this.on(i) && this.active !== i ? 10 : 0,
      color: '#1AFFFFFF',
      offsetX: 0,
      offsetY: 3
    })
    .onAreaChange((_old: Area, nw: Area) => {
      if (i === this.active) {
        this.activeGlobalY = Number(nw.globalPosition.y);
        this.resolveCap();
      }
    })
    .focusable(true)
    .stateStyles({ pressed: { .opacity(PRESS_OPACITY) } })
    .onFocus(() => { this.navFocus = i; })
    .onBlur(() => { if (this.navFocus === i) { this.navFocus = -1; } })
    .onHover((isHover: boolean) => { this.navHover = isHover ? i : -1; })
    .onClick(() => {
      if (i === this.active && i === 0) {
        this.onHome();
        return;
      }
      this.go(i);
    })
  }

  build() {
    Column() {
      // 滑动胶囊浮层：第一个子组件，z 序最低，沉在导航项图标底下——图标才能透出来。
      // 绝对定位到 active 项，切页时从旧 y 滑到新 y；不拦截点击。
      if (this.capY >= 0) {
        Column()
          .width(74)
          .height(44)
          .borderRadius(12)
          .backgroundColor('#FF8A3D')
          .shadow({
            radius: 14,
            color: '#4DFF8A3D',
            offsetX: 0,
            offsetY: 4
          })
          .position({ x: 7, y: this.capY })
          .hitTestBehavior(HitTestMode.None)
      }

      // 品牌标识：与桌面图标同一套橙黄渐变播放三角，透明底直接压在深色侧栏上。
      // 不再套橙色方块底和辉光，两层橙色叠在一起会糊成一片。
      Stack() {
        Image($r('app.media.nav_logo'))
          .width(36)
          .height(36)
          .objectFit(ImageFit.Contain)
          .draggable(false)
      }
      .width(88)
      .height(74)

      // 项间距 10：投影半径缩到 14 之后，这个间距刚好让每一项的晕各自独立、互不压边
      // 显示顺序：首页 / 点播 / 番剧 / 收藏 / 记录 / 直播 / 电台
      // 编号仍按 active 的约定走（2 直播、3 电台、4 收藏、5 记录），只调渲染顺序，
      // 这样各页传进来的 active 值不用跟着改。
      Column({ space: 8 }) {
        this.item(0)
        this.item(1)
        this.item(8)
        this.item(4)
        this.item(5)
        this.item(2)
        this.item(3)
      }
      .margin({ top: 2 })

      Blank()

      // 设置 / 关于：配置类入口，压到栏底与上面「看片」的分开
      Column({ space: 8 }) {
        this.item(6)
        this.item(7)
      }
      .margin({ bottom: 16 })
    }
    .width(88)
    .height('100%')
    .backgroundColor('#08FFFFFF')
    .border({ width: { right: 1 }, color: '#12FFFFFF' })
    .onAreaChange((_old: Area, nw: Area) => {
      if (this.navTopY < 0) {
        this.navTopY = Number(nw.globalPosition.y);
        this.resolveCap();
      }
    })
  }
}
