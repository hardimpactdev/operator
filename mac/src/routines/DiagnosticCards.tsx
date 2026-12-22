import { useState, type ReactNode } from "react";
import { Chevron, StatusIcon, type Tone } from "../ui";
import type { CommandRun, DecisionRecord } from "./history";
type Status = "success" | "failed" | "cancelled" | "pending" | "neutral";
export function outcomeStatus(status: string): Status {
  if (["completed", "success", "skipped"].includes(status)) return "success";
  if (["failed", "partial", "rejected"].includes(status)) return "failed";
  if (status === "cancelled") return "cancelled";
  if (["running", "planning"].includes(status)) return "pending";
  return "neutral";
}
export function decisionStatus(decision: DecisionRecord): Status {
  if (decision.purpose.endsWith("_error")) return "failed";
  const answer = decision.answer;
  if (answer && typeof answer === "object" && !Array.isArray(answer)) {
    const fields = answer as Record<string, unknown>;
    if (typeof fields.status === "string") return outcomeStatus(fields.status);
    if (decision.purpose === "typed_plan" && Array.isArray(fields.steps) && fields.steps.length) return "success";
  }
  if (decision.purpose === "routine_compatibility" && decision.reason === "Full compatible routine selected") return "success";
  return "neutral";
}
export function Disclosure({title, children, status = "neutral"}: {title: string; children: () => ReactNode; status?: Status}) {
  const [open,setOpen]=useState(false);
  const tone: Tone = status === "pending" ? "running" : status;
  const label = {success:"Succeeded",failed:"Failed",cancelled:"Cancelled",pending:"In progress",neutral:"Information"}[status];
  return <details className="diagnostic" open={open} onToggle={event=>setOpen(event.currentTarget.open)}><summary>{status !== "neutral" && <StatusIcon tone={tone} label={label}/>}<span className="diagnostic-title">{title}</span><Chevron/></summary>{open && <div className="diagnostic-body">{children()}</div>}</details>;
}
function label(key: string) {const text=key.replace(/([a-z])([A-Z])/g,"$1 $2").replaceAll("_"," ");return text.charAt(0).toUpperCase()+text.slice(1);}
function Value({value}: {value: unknown}) {
  if(value === null || value === undefined) return <span className="field-empty">Not provided</span>;
  if(typeof value === "boolean")return <span>{value ? "Yes" : "No"}</span>;
  if(typeof value !== "object")return <span className="field-value">{String(value)}</span>;
  const entries=Array.isArray(value) ? value.map((item,index)=>[String(index+1),item] as const) : Object.entries(value);
  return <div className="diagnostic-body">{entries.slice(0,40).map(([key,child])=>typeof child === "object" && child !== null ? <Disclosure key={key} title={`${label(key)} · ${Array.isArray(child) ? `${child.length} items` : `${Object.keys(child).length} fields`}`}>{()=> <Value value={child}/>}</Disclosure> : <div className="field-row" key={key}><span className="field-label">{label(key)}</span><Value value={child}/></div>)}{entries.length>40 && <p className="meta">{entries.length-40} more fields are in the copied diagnostic log.</p>}</div>;
}
const purposes: Record<string,string> = {routine_title_ranking:"Find matching saved commands",routine_compatibility:"Check saved command compatibility",route_outcome:"Choose an action",native_verification:"Verify the result",decomposition:"Plan the steps",routine_decomposition:"Plan the steps"};
export function DiagnosticCards({run}: {run: CommandRun}) {
  return <div className="diagnostics">
    {run.decisions.map((decision,index)=><Disclosure key={index} status={decisionStatus(decision)} title={`${index+1}. ${purposes[decision.purpose] || label(decision.purpose)} · ${decision.engine} · ${decision.milliseconds} ms`}>{()=> <><div className="field-row"><span className="field-label">Purpose</span><span>{label(decision.purpose)}</span></div>{decision.reason && <p>{decision.reason}</p>}<Disclosure title="Input and candidates">{()=> <Value value={decision.input}/>}</Disclosure><Disclosure title="Answer and scores">{()=> <Value value={decision.answer}/>}</Disclosure><p className="meta">{decision.model || decision.engine} · version {decision.version}</p></>}</Disclosure>)}
    <Disclosure title="Recording context">{()=> <Value value={run.context}/>}</Disclosure>
    <Disclosure title="Execution evidence" status={run.steps.length ? outcomeStatus(run.status) : "neutral"}>{()=> <>{run.steps.map((step,index)=><Disclosure key={step.id} status={outcomeStatus(step.status)} title={`${index+1}. ${step.step.action.replaceAll("_"," ")} · ${step.status}`}>{()=> <Value value={{target:step.step,requirements:step.contract,result:step.outcome}}/>}</Disclosure>)}{!run.steps.length && <p className="meta">No steps ran.</p>}</>}</Disclosure>
    <Disclosure title="Run information">{()=> <Value value={{id:run.id,created:run.created,source:run.source,status:run.status,durationMs:run.milliseconds,routineId:run.routineId,routineVersion:run.routineVersion,correction:run.correction}}/>}</Disclosure>
  </div>;
}
