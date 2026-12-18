import SwiftUI

extension View {
    /// Fades scrolled content out under the toolbar. The window toolbar has no background, so
    /// the system draws no scroll edge effect of its own and rows would show between its buttons.
    func fadingUnderToolbar() -> some View {
        mask {
            GeometryReader { proxy in
                VStack(spacing: 0) {
                    LinearGradient(
                        stops: [.init(color: .clear, location: 0.6), .init(color: .black, location: 1)],
                        startPoint: .top, endPoint: .bottom
                    )
                    .frame(height: proxy.safeAreaInsets.top)
                    Color.black
                }
                .ignoresSafeArea()
            }
        }
    }
}
