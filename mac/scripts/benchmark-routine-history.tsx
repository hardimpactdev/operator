import { renderToString } from "react-dom/server";
import { performance } from "node:perf_hooks";
import { CommandHistory } from "../src/routines/CommandHistory";
const runs = Array.from({length:100},(_,i)=>({version:1,id:String(i),created:"2026-09-24T08:00:00Z",request:`Open example ${i} and show its browser`,source:"voice",context:{appId:"com.example.app",appName:"Example"},status:i%2?"failed":"completed",milliseconds:200,message:"Example outcome",plan:{version:1,steps:Array.from({length:6},()=>({action:"ensure_control",control:"integrated_browser",target:{kind:"app",appId:"com.example.app"}}))},steps:[],decisions:Array.from({length:4},()=>({purpose:"candidate_selection",engine:"local",version:"1",milliseconds:30,input:{candidates:Array.from({length:15},(_,n)=>({name:`Candidate ${n}`,description:"Example candidate context for a synthetic performance benchmark."}))},answer:{choice:"none",probability:0.4}}))}));
const data = JSON.stringify(runs);
Object.assign(globalThis,{localStorage:{getItem:(key:string)=>key === "operator.commandHistory.v1" ? data : null}});
const timings:number[]=[];let html="";
for(let i=0;i<12;i++){const start=performance.now();html=renderToString(<CommandHistory compact copy={()=>{}}/>);if(i>1)timings.push(performance.now()-start);}
if (html.includes("<pre") || html.includes("app-icon") || (html.match(/class="run-summary"/g)||[]).length !== 20) throw new Error("Collapsed history eagerly rendered details or exceeded its initial page");
console.log(JSON.stringify({runs:runs.length,storageBytes:data.length,meanRenderMs:timings.reduce((a,b)=>a+b,0)/timings.length,htmlBytes:html.length,iconElements:(html.match(/app-icon/g)||[]).length,rawJsonBlocks:(html.match(/<pre/g)||[]).length},null,2));
