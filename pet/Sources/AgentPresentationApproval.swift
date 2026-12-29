import SwiftUI

/// The immutable selection and its preview ticket live and expire together.
/// A dismissed sheet discards its own ticket, never an operation handed off.
final class AgentApproval<Selection>: ObservableObject {
    private struct Offer {
        let selection: Selection
        let owner: ResourceAgent
        let ticket: AgentWork
        let alternate: AgentWork?
        func discard(except selected: AgentWork? = nil) {
            if selected !== ticket { owner.discard(ticket) }
            if let alternate, selected !== alternate { owner.discard(alternate) }
        }
    }
    @Published private var pending: Offer?
    var selection: Selection? { pending?.selection }
    deinit {
        if let offer = pending { DispatchQueue.main.async { offer.discard() } }
    }

    @discardableResult
    func present(_ selection: Selection, for subject: AgentSubject, alternate: AgentSubject? = nil, in model: AppModel) -> Bool {
        guard pending == nil, model.canAct, alternate != subject, let ticket = model.agent.preview(subject) else { return false }
        let second = alternate.flatMap(model.agent.preview)
        guard alternate == nil || second != nil else {
            model.agent.discard(ticket)
            return false
        }
        pending = Offer(selection: selection, owner: model.agent, ticket: ticket, alternate: second)
        return true
    }

    /// Choose one of the displayed operations. A reversible move cannot spend
    /// the permanent deletion ticket, even when the files are identical.
    func take(_ subject: AgentSubject, in model: AppModel) -> AgentWork? {
        guard let offer = pending, model.canAct,
              let work = offer.ticket.target == subject ? offer.ticket : offer.alternate,
              work.target == subject, work.phase == .preview, model.agent.current(work) else { return nil }
        pending = nil
        offer.discard(except: work)
        return work
    }

    func discard(_ model: AppModel) {
        guard let offer = pending, offer.owner === model.agent else { return }
        pending = nil
        offer.discard()
    }

    @ViewBuilder
    func controls(_ title: String, in model: AppModel, back: String = "返回修改", destructive: Bool = true,
                  close: @escaping () -> Void,
                  valid: @escaping (Selection) -> Bool, apply: @escaping (Selection, AgentWork) -> Void) -> some View {
        if let offer = pending {
            TimelineView(.periodic(from: Date(), by: 1)) { _ in
                let current = { self.pending?.ticket === offer.ticket && offer.ticket.phase == .preview &&
                    model.agent.current(offer.ticket) && model.canAct && valid(offer.selection) }
                let enabled = current()
                HStack {
                    Button(back) { if self.pending?.ticket === offer.ticket { self.discard(model) } }
                    Spacer()
                    if !enabled { Text("清单已变，请重新核实。").font(.callout) }
                    Button(title, role: destructive ? .destructive : nil) {
                        guard current(), let work = self.take(offer.ticket.target, in: model) else { return }
                        close()
                        apply(offer.selection, work)
                    }.buttonStyle(.borderedProminent).tint(destructive ? Color.red : nil).disabled(!enabled)
                }
            }
        }
    }
}
