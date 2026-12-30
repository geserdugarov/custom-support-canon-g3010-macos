import SwiftUI

/// The same vector drawing appears in the sidebar and app icon.
struct PrinterArt: View {
    private var shell: LinearGradient {
        LinearGradient(
            gradient: Gradient(colors: [
                Color(red: 0.27, green: 0.30, blue: 0.36), Color(red: 0.12, green: 0.14, blue: 0.18),
            ]), startPoint: .top, endPoint: .bottom)
    }
    private var inks: [Color] {
        [
            Color(red: 0.02, green: 0.68, blue: 0.88), Color(red: 0.94, green: 0.24, blue: 0.51),
            Color(red: 1, green: 0.75, blue: 0.08),
        ]
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(shell).frame(width: 86, height: 54).offset(y: -27)
            RoundedRectangle(cornerRadius: 3).fill(Color.white).frame(width: 72, height: 51).offset(y: -36)
                .shadow(color: Color.black.opacity(0.12), radius: 1)
            RoundedRectangle(cornerRadius: 12).fill(shell).frame(width: 122, height: 53).offset(y: -6)
            RoundedRectangle(cornerRadius: 12).fill(shell).frame(width: 138, height: 54).offset(y: 8)
                .shadow(color: Color.black.opacity(0.18), radius: 3, y: 4)
            Capsule().fill(Color.black.opacity(0.65)).frame(width: 112, height: 2).offset(y: -14)
            Circle().fill(Color(red: 0.26, green: 0.93, blue: 0.77)).frame(width: 5, height: 5).offset(
                x: -57, y: -4)
            HStack(spacing: 2) {
                ForEach(0..<3) { i in
                    Capsule().fill(inks[i]).frame(width: 3, height: 14)
                }
            }.offset(x: 55, y: 9)
            RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.75))
                .frame(width: 90, height: 16).offset(y: 20)
            RoundedRectangle(cornerRadius: 3).fill(Color.white).frame(width: 74, height: 43).offset(y: 41)
                .shadow(color: Color.black.opacity(0.15), radius: 2, y: 2)
            LinearGradient(gradient: Gradient(colors: inks), startPoint: .leading, endPoint: .trailing)
                .frame(width: 60, height: 13).offset(y: 39)
            Capsule().fill(Color.gray.opacity(0.35)).frame(width: 60, height: 3).offset(y: 52)
        }
        .frame(width: 150, height: 140)
    }
}
