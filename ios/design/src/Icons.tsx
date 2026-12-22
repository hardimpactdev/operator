// Stand-ins for the SF Symbols the SwiftUI keyboard uses (names in comments).
type P = { size?: number };
const svg = (size: number, children: React.ReactNode, viewBox = "0 0 24 24") => (
  <svg width={size} height={size} viewBox={viewBox} fill="none" stroke="currentColor" strokeWidth={1.8}
       strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">{children}</svg>
);

// mic.fill
export const Mic = ({ size = 22 }: P) => svg(size, <>
  <rect x="9" y="3" width="6" height="11" rx="3" fill="currentColor" stroke="none" />
  <path d="M5.5 11a6.5 6.5 0 0 0 13 0M12 17.5V21" />
</>);
// stop.fill
export const Stop = ({ size = 14 }: P) => svg(size, <rect x="5" y="5" width="14" height="14" rx="3.5" fill="currentColor" stroke="none" />);
// delete.left
export const DeleteLeft = ({ size = 22 }: P) => svg(size, <>
  <path d="M9 5h10a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H9l-6-7z" />
  <path d="m11.5 9.5 5 5m0-5-5 5" />
</>);
// return.left
export const Return = ({ size = 22 }: P) => svg(size, <path d="M20 5v6a3 3 0 0 1-3 3H5m0 0 4-4m-4 4 4 4" />);
// Enter key: five bars. Stroke 54 in this box matches the 1.8 key icons at 22 pt.
export const EnterBars = ({ size = 22 }: P) => (
  <svg width={size} height={size} viewBox="0 0 700 698" fill="none" stroke="currentColor"
       strokeWidth={54} strokeLinecap="round" aria-hidden="true">
    <path d="M130 239V459M240 143V555M350 62V636M460 143V555M570 239V459" />
  </svg>
);
// globe
export const Globe = ({ size = 24 }: P) => svg(size, <>
  <circle cx="12" cy="12" r="9" /><path d="M3 12h18M12 3c2.5 2.7 3.6 5.7 3.6 9s-1.1 6.3-3.6 9c-2.5-2.7-3.6-5.7-3.6-9S9.5 5.7 12 3z" />
</>);
// arrow.uturn.backward
export const Undo = ({ size = 16 }: P) => svg(size, <path d="M9 14 4 9l5-5M4 9h10.5a5.5 5.5 0 0 1 0 11H11" />);
// note.text.badge.plus (simplified)
export const Note = ({ size = 16 }: P) => svg(size, <>
  <path d="M14 3H6a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V9z" /><path d="M14 3v6h6M8 13h8M8 17h5" />
</>);
// checkmark
export const Check = ({ size = 16 }: P) => svg(size, <path d="m5 12.5 4.5 4.5L19 7.5" />);
// xmark
export const Close = ({ size = 14 }: P) => svg(size, <path d="M6 6l12 12M18 6 6 18" />);
// exclamationmark.triangle
export const Warning = ({ size = 16 }: P) => svg(size, <><path d="M12 4 2.5 20h19z" /><path d="M12 10v4.5M12 17.5v.01" /></>);
// arrow.up.forward.app
export const OpenApp = ({ size = 14 }: P) => svg(size, <><rect x="3" y="7" width="14" height="14" rx="3.5" /><path d="M13 3h8v8M21 3l-9 9" /></>);
// arrow.up (Messages send)
export const Send = ({ size = 16 }: P) => svg(size, <path d="M12 19V5m-6 6 6-6 6 6" />);
// wifi.slash
export const WifiOff = ({ size = 16 }: P) => svg(size, <>
  <path d="M2 8.5a15 15 0 0 1 20 0M5 12a10.5 10.5 0 0 1 14 0M8.5 15.5a5.5 5.5 0 0 1 7 0" />
  <circle cx="12" cy="19" r="1" fill="currentColor" stroke="none" />
  <path d="M3 3l18 18" />
</>);
// pause.fill and play.fill, traced from the SF Symbols the keyboard draws.
// `size` is the font size. Regular is the bar (13 pt); semibold is the strip (12 pt).
const GLYPH = {
  pause: {
    regular: { w: 59.566, h: 80.734, d: "M6.524 80.734H17.62c4.248 0 6.473-2.237 6.473-6.525V6.524C24.093 2.022 21.868 0 17.62 0H6.524C2.226 0 0 2.237 0 6.524v67.685c0 4.288 2.226 6.525 6.524 6.525zM41.997 80.734h11.095c4.237 0 6.474-2.237 6.474-6.525V6.524C59.566 2.022 57.329 0 53.092 0H41.997C37.698 0 35.473 2.237 35.473 6.524v67.685c0 4.288 2.225 6.525 6.524 6.525z" },
    semibold: { w: 64.431, h: 85.353, d: "M7.362 85.353H19.044c4.834 0 7.326-2.5 7.326-7.363V7.362C26.37 2.419 23.878 0 19.044 0H7.362C2.492 0 0 2.5 0 7.362v70.628c0 4.863 2.438 7.363 7.362 7.363zM45.423 85.353H57.105c4.826 0 7.325-2.5 7.325-7.363V7.362C64.43 2.419 61.931 0 57.105 0H45.423c-4.87 0-7.362 2.5-7.362 7.362v70.628c0 4.863 2.437 7.363 7.362 7.363z" },
  },
  play: {
    regular: { w: 72.9, h: 81.98, d: "M0 74.872C0 79.692 2.769 81.98 6.111 81.98c1.444 0 2.99-.453 4.463-1.257L67.458 47.497C71.495 45.113 72.9 43.567 72.9 40.99c0-2.577-1.405-4.123-5.442-6.507L10.574 1.257C9.101.453 7.555 0 6.111 0 2.769 0 0 2.288 0 7.108z" },
    semibold: { w: 77.525, h: 86.962, d: "M0 78.402C0 84.117 3.439 86.962 7.577 86.962c1.754 0 3.635-.522 5.428-1.53l58.264-33.994c4.313-2.535 6.256-4.616 6.256-7.957 0-3.341-1.943-5.422-6.256-7.956L13.005 1.53C11.212.522 9.331 0 7.577 0 3.439 0 0 2.845 0 8.56z" },
  },
} as const;
type Weight = keyof typeof GLYPH.play;
const glyph = (name: keyof typeof GLYPH, size: number, weight: Weight) => {
  const g = GLYPH[name][weight];
  return (
    <svg width={size * g.w / 100} height={size * g.h / 100} viewBox={`0 0 ${g.w} ${g.h}`} fill="currentColor" aria-hidden="true">
      <path d={g.d} />
    </svg>
  );
};
export const Pause = ({ size = 13, weight = "regular" }: P & { weight?: Weight }) => glyph("pause", size, weight);
export const Play = ({ size = 13, weight = "regular" }: P & { weight?: Weight }) => glyph("play", size, weight);
// Same stroke as return and xmark, for the full keyboard's record bar.
export const PauseLine = ({ size = 22 }: P) => svg(size, <path d="M9 6v12M15 6v12" />);
export const PlayLine = ({ size = 22 }: P) => svg(size, <path d="M9 6.5v11l8.5-5.5z" />);
