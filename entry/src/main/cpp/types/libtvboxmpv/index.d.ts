export const init: () => number;
export const attach: (surfaceId: string, width: number, height: number) => number;
/** headers: 按行 "Name: value"，空串表示无 */
export const load: (url: string, headers: string) => number;
export const setOption: (name: string, value: string) => number;
export const command: (...args: string[]) => number;
export const pause: (paused: boolean) => number;
/** 秒 */
export const seek: (seconds: number) => number;
export const getNumber: (name: string) => number;
export const getString: (name: string) => string;
/** 最近一次 MPV_EVENT_END_FILE 的 reason，-1 = 无 */
export const endReason: () => number;
export const destroy: () => number;
