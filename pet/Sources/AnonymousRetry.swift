import AppKit
import SwiftUI
import CryptoKit

extension AnonymousSample {
    // The receipt can only restrict which original pages are sent.
    // Rebuild every message from the canonical sample. No prior answer,
    // local ID, filename or receipt value enters a model message.
    func retrying(_ data:Data,_ full:WorkBatch)->WorkBatch? {
        guard full.groups.isEmpty,full.repeatPages==nil,full.parentReceipt==nil,
              data.count<=8<<20,let old=try? JSONDecoder().decode(Report.self,from:data),
              old.source=="provided_input",old.freeze==freeze,old.requests.count==full.totalPages,
              old.results.count==groups.count,old.accountedUSD.isFinite,old.accountedUSD>=0 else{return nil}
        var selected=[Int]()
        var cost=0.0
        for (i,entry) in old.requests.enumerated(){
            let meter=entry.transport
            guard entry.page==i,meter.sent,meter.status==200,
                  let n=meter.output,let input=meter.input,let hits=meter.cacheHits,
                  let usd=meter.estimateUSD,usd.isFinite,usd>=0,
                  (1...CleanupQuestion.maxInput).contains(input),(0...input).contains(hits),
                  (1...CleanupQuestion.maxOutput).contains(n) else{return nil}
            if let cap=meter.outputLimit,cap<n || cap>CleanupQuestion.maxOutput{return nil}
            cost+=usd
            if entry.outcome=="accepted" {
                guard meter.finish==nil || meter.finish=="stop" else{return nil}
            }else{
                guard entry.outcome=="unreliable",
                      meter.finish=="length" || (meter.finish==nil && meter.outputLimit==nil && n==1536)
                else{return nil}
                selected.append(i)
            }
        }
        guard abs(cost-old.accountedUSD)<0.00000001,!selected.isEmpty else{return nil}
        // Reconstruct only the accepted values. Every index, state, option,
        // page and identifier must match the original local projection.
        var ranked=[Int:PriorityChoice](),slots=[Int:Int]()
        for row in old.results where row.state=="accepted" {
            guard let i=full.lookup[row.id],let page=row.page,full.pages.indices.contains(page),
                  let rank=row.rank,(1...full.pages[page].count).contains(rank),
                  let raw=row.verdict,let call=CleanupQuestion.Call(rawValue:raw),
                  full.facts[i].options.contains(call) else{return nil}
            let slot=full.pages[page].lowerBound+rank
            if let other=slots.updateValue(i,forKey:slot),other != i{return nil}
            ranked[i] = .init(id:row.id,page:page+1,rank:rank,call:call)
        }
        var observed=[Int:NeutralQuestion.Finding]()
        for (index,row) in old.comparisons.enumerated() where row.state=="accepted" {
            guard let choice=row.decision,let reason=row.reason else{return nil}
            observed[index] = .init(index:row.position,choice:choice,reason:reason)
        }
        guard render(full,isolated:false,spent:old.accountedUSD,requests:old.requests,
                     ranked:ranked,observed:observed)==data else{return nil}
        var retry=full
        retry.repeatPages=selected
        retry.parentReceipt=SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
        return retry
    }
}

// A separate read-only review window. No pet timers, scanner, auto-care,
// silent keychain lookup or network request runs on launch.
final class AnonymousReviewDelegate:NSObject,NSApplicationDelegate,NSWindowDelegate {
    private var window:NSWindow?
    func applicationDidFinishLaunching(_ notification:Notification){
        let content=AnonymousReviewView(standaloneClose:{NSApp.terminate(nil)})
        let host=NSHostingController(rootView:content)
        host.sizingOptions=[.preferredContentSize,.minSize]
        let panel=NSWindow(contentViewController:host)
        panel.title="鲸鱼娘 · 匿名核对"
        panel.styleMask=[.titled,.closable]
        panel.isReleasedWhenClosed=false
        panel.delegate=self
        window=panel
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
    }
    func windowWillClose(_ notification:Notification){NSApp.terminate(nil)}
}
