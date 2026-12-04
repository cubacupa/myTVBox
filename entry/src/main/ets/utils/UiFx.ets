import { deviceInfo } from '@kit.BasicServicesKit';

/**
 * 交互形态判定。
 *
 * 电视是遥控指针操作：焦点靠 onFocus 的 1.05 放大来体现，没有「按住」这个动作。
 * 平板 / 手机是手指按压，按下时必须立刻有反馈，否则用户会觉得点空了。
 * 所以在电视上把按下反馈的值设成「无变化」，同一份代码两边都不吃亏。
 */
export const IS_TV: boolean = deviceInfo.deviceType === 'tv';

/** 按下态不透明度：电视 1（等同没加），触摸设备压暗一档 */
export const PRESS_OPACITY: number = IS_TV ? 1 : 0.72;
