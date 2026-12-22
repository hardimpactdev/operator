import { Globe, Mic, Send } from "./Icons";

/** iPhone 16 Pro Max in points (440 × 956), with a Messages-like app so the keyboard is seen in
 *  context. Only the keyboard is the design; the rest stands in for iOS. */
export function Phone({ children, draft, cursor, micOn }: { children: React.ReactNode; draft: string; cursor?: number; micOn: boolean }) {
  const at = cursor ?? draft.length;
  return (
    <div className="phone">
      <div className="screen">
        <StatusBar micOn={micOn} />
        <div className="app" data-annotate="host app (Messages, not part of the design)">
          <div className="app-nav">
            <span className="back">‹</span>
            <span className="contact"><span className="avatar">S</span>Sam</span>
            <span />
          </div>
          <div className="thread">
            <div className="bubble them">Are you still coming tonight?</div>
            <div className="bubble me">Yes! Leaving the office soon</div>
            <div className="bubble them">Great. Can you pick up something to drink on the way?</div>
          </div>
          <div className="composer">
            <div className="field">
              {draft ? <><span>{draft.slice(0, at)}</span><span className="caret" /><span>{draft.slice(at)}</span></>
                     : <><span className="caret" /><span className="placeholder">iMessage</span></>}
            </div>
            <span className="send"><Send /></span>
          </div>
        </div>
        <div className="sheet" data-annotate="keyboard sheet">
          {children}
          <div className="system-strip" data-annotate="iOS keyboard strip (system, cannot change)">
            <Globe /><Mic size={24} />
          </div>
          <div className="home-indicator" />
        </div>
      </div>
    </div>
  );
}

function StatusBar({ micOn }: { micOn: boolean }) {
  return (
    <div className="status-bar">
      <span className="time">9:41</span>
      <span className="island">{micOn && <span className="mic-dot" title="Microphone in use" />}</span>
      <span className="icons">
        <svg width="18" height="12" viewBox="0 0 18 12"><g fill="currentColor"><rect x="0" y="8" width="3" height="4" rx="1" /><rect x="5" y="5.5" width="3" height="6.5" rx="1" /><rect x="10" y="3" width="3" height="9" rx="1" /><rect x="15" y="0" width="3" height="12" rx="1" /></g></svg>
        <svg width="16" height="12" viewBox="0 0 16 12"><path fill="currentColor" d="M8 2.2c2.3 0 4.4.9 6 2.4l1.2-1.3A10.2 10.2 0 0 0 8 .4C5.2.4 2.7 1.5.8 3.3L2 4.6a8.3 8.3 0 0 1 6-2.4zm0 3.6c1.3 0 2.5.5 3.4 1.3l1.2-1.3A6.7 6.7 0 0 0 8 4C6.2 4 4.6 4.7 3.4 5.8l1.2 1.3c.9-.8 2.1-1.3 3.4-1.3zm0 3.6c.4 0 .8.1 1.1.4L8 11.6 6.9 9.8c.3-.3.7-.4 1.1-.4z" /></svg>
        <span className="battery"><span /></span>
      </span>
    </div>
  );
}
