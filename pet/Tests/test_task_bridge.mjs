import assert from "node:assert/strict";
import { collectTaskLinks } from "../task_bridge.mjs";

const home="/home/example", wd="Documents/ChatGPT/Demo", cwd=home+"/"+wd;
const id="11111111-2222-3333-4444-555555555555";
const root={home,roots:[wd],scratchIDs:[id],threads:[{id,cwd}],observed:100};
function api(text, status="completed"){
    const result={thread:{cwd,id,status:{type:"notLoaded"}},page:{},turns:[
        {id:"local",status,startedAt:50,completedAt:95,nextItemCursor:"older",items:[
            {type:"agentMessage",phase:"final_answer",text},
            {type:"userMessage",text:"private user input"},
            {type:"commandExecution",cwd:cwd+"/work/media",command:"private command"}
        ]}
    ]};
    return async q=>{
        assert.equal(q.maxOutputCharsPerItem,0);
        assert.equal(q.includeOutputs,false);
        assert.equal(q.threadId,id);
        if(q.itemCursor)return {threadId:id,turnId:"local",items:[
            {type:"fileChange",status:"completed",changes:[{path:"work/scenes/test.txt"},{path:"work/../escape"}]}
        ]};
        return result;
    };
}
const text="已完成。[video]("+cwd+"/outputs/movie.mp4) [preview]("+cwd+"/work/look/index.html) [a]("+home+"/.codex/visualizations/2026/01/01/"+id+"/report.html)";
const ok=await collectTaskLinks({...root,read:api(text)});
const t=ok.threads[0], r=t.turns[0];
assert.equal(r.state,"delivery");
assert.deepEqual(r.work,["media","scenes"]);
assert.deepEqual(r.cited,["look"]);
assert.deepEqual(r.pins,["look/index.html"]);
const deeper=await collectTaskLinks({...root,read:api(text+" [x](./work/look/run3/video.png?rev=1) [y](work/look/cue1/photo.jpg#time)")});
const event=deeper.threads[0].turns[0];
assert.deepEqual(event.pins,["look/index.html","look/run3","look/cue1"]);
assert.doesNotMatch(JSON.stringify(event),/photo\.jpg|video\.png/);
const rootPin=await collectTaskLinks({...root,read:api(text+" [root](work/look/)")});
assert.ok(rootPin.threads[0].turns[0].pins.includes("look"));
assert.deepEqual(r.outputs,["movie.mp4"]);
assert.equal(t.scratch.linked,true);
assert.equal(t.live,"ended");
assert.doesNotMatch(JSON.stringify(ok),/private user|private command|已完成|report\.html/);
for(const phrase of ["尚未完成","还差一部分","not completed"]){
    const v=await collectTaskLinks({...root,read:api(phrase+text)});
    assert.equal(v.threads[0].turns[0].state,"unfinished");
}
const stop=await collectTaskLinks({...root,read:api(text,"interrupted")});
assert.equal(stop.threads[0].live,"stopped");
assert.equal(stop.threads[0].turns[0].state,"stopped");
const off=await collectTaskLinks({...root,roots:[],read:api(text)});
assert.equal(off.threads[0].wd,"");
assert.deepEqual(off.threads[0].turns,[]);
assert.equal(off.threads[0].scratch.linked,true);
await assert.rejects(collectTaskLinks({...root,read:async()=>{throw new Error("unavailable")}}));
await assert.rejects(collectTaskLinks({...root,roots:[],scratchIDs:[],read:api(text)}));
console.log("Task handoff checks passed");
