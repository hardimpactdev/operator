import { expect, test } from "bun:test";
import { newRun } from "../src/routines/history";
import { visibleSteps } from "../src/routines/stepView";
import { requiredContext } from "../src/routines/contracts";
test("failed routine preserves successful, failed and unattempted steps in order", () => {
  const run = newRun("test", "Open T3 then browser then position", {appId:"t3",appName:"T3 Code"});
  run.plan = {version:1,steps:[{action:"activate_app",target:{kind:"app",appId:"t3"}},{action:"ensure_control",target:{kind:"previous"},control:"integrated_browser"},{action:"position_window",target:{kind:"previous"},layout:"right_half"}]};
  run.status="partial";
  run.steps=[{id:"0",step:{action:"activate_app",appId:"t3"},started:"",milliseconds:10,status:"completed",outcome:{status:"success",code:"active",message:"Active"}},{id:"1",step:{action:"ensure_control",appId:"t3",control:"integrated_browser"},started:"",milliseconds:20,status:"failed",outcome:{status:"failed",code:"context_changed",message:"The selected thread changed."}}];
  const steps=visibleSteps(run);
  expect(steps.map(s=>s.status)).toEqual(["completed","failed","not_run"]);
  expect(steps[1].title).toBe("Open integrated browser");
  expect(steps[1].reason).toBe("The selected thread changed.");
  expect(steps[0].target).toBe("T3 Code");
  expect(steps[2].title).toBe("Position window · right half");
  run.status="running";expect(visibleSteps(run)[2].status).toBe("waiting");
  run.status="cancelled";expect(visibleSteps(run)[2].status).toBe("not_run");
});
test("context requirements depend on action, not an app-specific thread type",()=>{
 expect(requiredContext("position_window")).toEqual(["application","window"]);
 expect(requiredContext("ensure_control")).toEqual(["application","window","content"]);
 expect(requiredContext("quit_app")).toEqual(["application"]);
});
