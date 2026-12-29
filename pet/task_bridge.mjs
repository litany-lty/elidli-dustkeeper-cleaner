// Pure adapter for the Codex host. The caller supplies an approved local
// project allowlist, minimal thread headers and the official read_thread.
// Never run commands, persist a transcript, display item text or fetch links.
export async function collectTaskLinks({home, roots, threads, observed, read, scratchIDs=[], partial=false}) {
    if (!/^\/[^/]+\/[^/]+$/u.test(home) || !Number.isSafeInteger(observed) ||
        !Array.isArray(threads) || !Array.isArray(roots) || typeof read !== "function")
        throw new Error("Invalid task scope");
    const blocked = /[\x00-\x1f\x7f\\:]|[\u202a-\u202e\u2066-\u2069]|(?:^|\/)(?:\.|antigravity|application-local\.|secrets?|credentials?|passwords?|auth(?:\/|\.|$)|cookies?|keychains?|tokens?|private\/)/iu;
    const valid = p => typeof p === "string" && p.length>0 && p.length<1536 &&
        !blocked.test(p) && p.split("/").every(c => c && c.trim()===c);
    const allowed = new Set(roots.filter(p => valid(p) &&
        /^Documents\/(?:Codex\/\d{4}-\d{2}-\d{2}(?:-codex)?\/[^/]+|ChatGPT\/[^/]+|(?!Codex$|ChatGPT$)[^/]+)$/u.test(p)));
    const id = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;
    const collected = [], ids = new Set(), labs=new Set(scratchIDs.filter(k=>id.test(k)));
    let eventCount=0;
    for (const header of threads) {
        if (!header || typeof header.cwd!=="string" || !header.cwd.startsWith(home+"/")) continue;
        const wd=header.cwd.slice(home.length+1);
        if ((!allowed.has(wd) && !labs.has(header.id)) || !id.test(header.id) || ids.has(header.id)) continue;
        if (collected.length>=1024) {partial=true;break}
        const root=header.cwd+"/", key=header.id;
        const thread={key,wd:allowed.has(wd)?wd:"",live:"unknown",incomplete:false,turns:[]};
        const scratch={end:0,linked:false,final:false};
        if(labs.has(key)) thread.scratch=scratch;
        const scratchRoot=home+"/.codex/visualizations/";
        const request = options => read({threadId:key,includeOutputs:false,maxOutputCharsPerItem:0,itemLimit:thread.wd ? 100:1,...options});
        const seen=new Set();
        ids.add(key);
        try {
            let cursor;
            for (let page=0;page<16;page++) {
                const result=await request({cursor,turnLimit:10});
                if (result.thread.id!==key || result.thread.cwd!==header.cwd || !Array.isArray(result.turns))
                    throw new Error("Thread changed");
                if (!page) {
                    const last = result.turns[0];
                    if (result.thread.status?.type==="active" || last?.status==="inProgress") thread.live="busy";
                    else if (last?.status==="interrupted" || last?.status==="failed") thread.live="stopped";
                    else if (last?.status==="completed" && !last.error && last.completedAt) thread.live="ended";
                }
                for (const turn of result.turns) {
                    if (!turn.id || seen.has(turn.id)) {thread.incomplete=true;continue}
                    seen.add(turn.id);
                    const start=turn.startedAt, end=turn.completedAt;
                    if (!Number.isSafeInteger(start) || start<=0 || !Number.isSafeInteger(end) || end<start || end>observed) {
                        thread.incomplete=true; continue;
                    }
                    const work=new Set(),cited=new Set(),outputs=new Set(),pins=new Set();
                    let final="";
                    function area(path,set) {
                        if (!thread.wd || typeof path!=="string") return;
                        if (!path.startsWith("/")) path=root+path;
                        if (!path.startsWith(root+"work/")) return;
                        const rel=path.slice(root.length+5);
                        if (valid(rel)) {
                            set.add(rel.split("/")[0]);
                            // Protect the entire top child of a cited file. Do not
                            // transmit the rest of the path, even for a deep link.
                            if (set===cited) pins.add(rel.split("/").slice(0,2).join("/"));
                        }
                    }
                    function visit(items) {
                        for (const it of items) {
                            if (it.type==="commandExecution") area(it.cwd,work);
                            if (it.type==="fileChange" && it.status==="completed") {
                                for (const c of it.changes || []) {
                                    area(c.path,work);area(c.kind?.move_path,work);
                                }
                            }
                            if (it.type==="agentMessage" && it.phase==="final_answer" && !final) final=it.text||"";
                        }
                    }
                    visit(turn.items);
                    let next=turn.nextItemCursor;
                    for (let n=0;thread.wd && next && n<16;n++) {
                        const batch=await request({itemCursor:next});
                        if (batch.threadId!==key || batch.turnId!==turn.id || next===batch.nextItemCursor)
                            throw new Error("Wrong item cursor");
                        visit(batch.items);
                        next=batch.nextItemCursor;
                    }
                    function link(value) {
                        let path;
                        try {path=decodeURIComponent(value)}catch{return}
                        if (path.startsWith("file://"))path=path.slice(7);
                        if (path.startsWith("~/"))path=home+path.slice(1);
                        if(path.startsWith(scratchRoot) && path.includes("/"+key+"/"))scratch.linked=true;
                        if (!thread.wd)return;
                        // URL fragments, trailing slashes and Markdown links relative
                        // to an allowed project's work/ tree are vetoes only.
                        const safe=path.split(/[?#]/u,1)[0].replace(/\/+$/u,"").replace(/^\.\//u,"");
                        if (safe.startsWith(root+"work/") || safe.startsWith("work/")) area(safe,cited);
                        if (!path.startsWith(root) || /[?#]/u.test(path))return;
                        if (!path.startsWith(root+"outputs/"))return;
                        const rel=path.slice(root.length+8);
                        if (valid(rel)) outputs.add(rel);
                    }
                    for (const m of final.matchAll(/\]\(\s*<?((?:(?:file:\/\/)?(?:\/|~\/)|(?:\.\/)?work\/)[^)\n\r><]+)>?\s*\)/gu))link(m[1]);
                    for (const m of final.matchAll(/[\x60<]((?:(?:file:\/\/)?(?:\/|~\/)|(?:\.\/)?work\/)[^\x60\n\r<>]+)[\x60>]/gu))link(m[1]);
                    const hold=/(?:未(?:完成|交付|达标|通过|收尾|结束|做完|成功)|没(?:有)?(?:完成|交付|达标|通过|做完)|中断|暂停|卡在|阻塞|卡住|尚[未需]|还差|还[有剩].{0,15}(?:要做|没|等|需)|待(?:你|您|确认|审|补)|请(?:你|您|先)|等你|需要(?:你|您)|进行中|待续|暂时无法|无法完成|\b(?:unfinished|incomplete|pending|blocked|not (?:yet )?(?:completed?|finished|delivered))\b)/iu.test(final);
                    const positive=/(?:已(?:经)?(?:完成|交付|做好|做完|导出|生成|修复|更新|验收|通过|发[布送]|打包|处理|合并|部署|上线|渲染|替换|整理)|(?:步全部完成|交付完成|验收通过|完成交付)|(?:交付|做完|完成|修好|生成|导出|做好|整理好)了|\b(?:completed|delivered|finished)\b)/iu.test(final);
                    if (end>scratch.end){
                        scratch.end=end;
                        scratch.final=!!final && !hold && turn.status==="completed" && !turn.error;
                    }
                    if (work.size+cited.size+outputs.size===0) continue;
                    if (++eventCount>12000 || outputs.size>128 || work.size>512 || cited.size>512)
                        throw new Error("Scope too large");
                    const state=(turn.status!=="completed" || turn.error) ? "stopped":
                        !final || hold ? "unfinished":positive ? "delivery":"answer";
                    thread.turns.push({start,end,state,partial:!!next,work:[...work],cited:[...cited],outputs:[...outputs],...(!next && pins.size && pins.size<=256 && final ? {pins:[...pins]}:{})});
                }
                const more=result.page?.nextCursor;
                if (!more)break;
                if (more===cursor || page===15){thread.incomplete=true;break}
                cursor=more;
            }
        }catch{thread.incomplete=true;thread.live="unknown"}
        if(thread.live==="ended" && !scratch.final)thread.live="unknown";
        collected.push(thread);
    }
    if (!collected.length || !collected.some(t=>t.turns.length || t.scratch?.end))
        throw new Error("No matching task events. Keep the old index.");
    return {observed,partial:!!partial,threads:collected};
}
