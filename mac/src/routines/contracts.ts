import { skillVersion } from "./skills";
import type { Step } from "./plan";
/** Fixed executor contracts, not conditions supplied by a language model. */
export const contractVersion = "operator-native-contracts-v2";
export type ContextDimension = "application" | "window" | "content";
export function requiredContext(action: Step["action"]): ContextDimension[] {
  if (action === "switch_room" || action === "open_link" || action === "open_url") return [];
  if (action === "ensure_control") return ["application", "window", "content"];
  if (action === "ensure_skill" || action === "position_window" || action === "close_window") return ["application", "window"];
  return ["application"];
}
export type ActionContract = { context: ContextDimension[]; version: string; preconditions: string[]; postconditions: string[] };
export function actionContract(step: Pick<Step,"action">): ActionContract {
  const common = ["Target is a resolved installed app other than Operator", "Request has not been cancelled"];
  switch(step.action) {
    case "activate_app": return {version:contractVersion,context:requiredContext(step.action),preconditions:common,postconditions:["Target process is running and frontmost"]};
    case "position_window": return {version:contractVersion,context:requiredContext(step.action),preconditions:[...common,"Requested display remains connected","Accessibility permission is available","Target app and focused window remain unchanged during verification"],postconditions:["Target app is frontmost","Window is on the requested display","Window bounds match the requested work-area layout within six points"]};
    case "ensure_skill": return {version:skillVersion,context:requiredContext(step.action),preconditions:[...common,"Explicit control trial enabled","Registered app, skill and desired state","Focused window identified, no modal dialog","Unique visible enabled AXPress control from a fresh bounded scan"],postconditions:["A separate fresh read positively confirms the requested selected tab or sidebar state"]};
    case "ensure_control": return {version:contractVersion,context:requiredContext(step.action),preconditions:[...common,"T3 Code named-control adapter is supported","Accessibility permission is available","Required application, window and content context remains unchanged","Required controls are uniquely identified and enabled"],postconditions:["Integrated browser address field is visible, or terminal toggle state is on, as requested"]};
    case "close_window": return {version:contractVersion,context:requiredContext(step.action),preconditions:[...common,"At most one target process exists","Accessibility permission is available","Focused or main window has an accessible close button"],postconditions:["Original target window is absent from its app window list, or target process has terminated"]};
    case "quit_app": return {version:contractVersion,context:requiredContext(step.action),preconditions:[...common,"At most one target process exists","Use graceful termination only; do not escalate or dismiss save dialogs"],postconditions:["Target process has terminated or was already stopped"]};
    case "switch_room": return {version:contractVersion,context:requiredContext(step.action),preconditions:["Rooms is installed (~/.local/bin/rooms)","Room words are passed to Rooms unchanged; Rooms owns the lookup","Request has not been cancelled"],postconditions:["Rooms reports the room entered with every window in place and its app state shown (status completed)"]};
    case "open_link": return {version:contractVersion,context:requiredContext(step.action),preconditions:["The URL is one of your custom triggers, exactly as entered","The scheme is not file, javascript, data, about, blob or vbscript","A registered app handles the URL","Request has not been cancelled"],postconditions:["The app that handles the URL is running and frontmost (whether it acted on the URL is not verified)"]};
    case "open_url": return {version:contractVersion,context:requiredContext(step.action),preconditions:["The address is the only web address in the spoken request, said in full","It is an http or https address with a dotted host and no user name or password","A named browser is installed","Request has not been cancelled"],postconditions:["The browser is running and frontmost (whether the page loaded is not verified)"]};
    case "kill_app": return {version:contractVersion,context:requiredContext(step.action),preconditions:[...common,"At most one target process exists","Explicit force-quit operation is requested"],postconditions:["Target process has terminated or was already stopped"]};
  }
}
