import SwiftUI

/// Shared by a finding, its readout and its local review action.
func ReviewRow<L:View,R:View>(_ label:L, _ value:R, alignment:VerticalAlignment = .center,
                                spacing:CGFloat? = nil, gap:CGFloat? = nil)->some View {
    HStack(alignment:alignment,spacing:spacing){
        label
        Spacer(minLength:gap)
        value
    }
}

func ReviewLabel<T:View,D:View>(_ title:T, _ detail:D, spacing:CGFloat=4)->some View {
    VStack(alignment:.leading,spacing:spacing){
        title
        detail
    }
}

/// Keep the same baseline and gap when a review has several controls.
func ReviewRow<L:View,R:View>(_ label:L, alignment:VerticalAlignment = .center, spacing:CGFloat? = nil,
                                @ViewBuilder controls:()->R)->some View {
    ReviewRow(label,controls(),alignment:alignment,spacing:spacing)
}

extension View {
    func reviewNote(_ font:Font = .callout)->some View {
        self.font(font).foregroundStyle(.secondary)
    }

    func reviewExplanation()->some View {
        reviewNote().fixedSize(horizontal:false,vertical:true)
    }
}
