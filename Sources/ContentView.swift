import SwiftUI

struct ContentView: View {
    @StateObject private var engine = MultiCamEngine()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            PreviewView(engine: engine)
                .ignoresSafeArea()

            VStack {
                statusBar
                Spacer()
                controlBar
            }
            .padding()
        }
        .onAppear {
            engine.prepare()
        }
    }

    /// 顶部状态行：准备情况、错误和保存结果都显示在这里。
    private var statusBar: some View {
        Text(engine.statusMessage)
            .font(.subheadline)
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
            .padding(.top, 8)
    }

    private var controlBar: some View {
        VStack(spacing: 14) {
            if engine.isRecording {
                Text(timeString(engine.elapsed))
                    .font(.system(.title3, design: .monospaced).bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.45), in: Capsule())
            }

            HStack {
                swapButton
                Spacer()
                recordButton
                Spacer()
                // 与左侧切换按钮等宽的占位，让录制按钮保持居中。
                Color.clear
                    .frame(width: 64, height: 44)
            }
        }
    }

    private var swapButton: some View {
        Button {
            engine.swapCameras()
        } label: {
            VStack(spacing: 2) {
                Image(systemName: "arrow.triangle.2.circlepath.camera")
                    .font(.title3)
                Text("切换")
                    .font(.caption)
            }
            .foregroundStyle(.white)
            .frame(width: 64, height: 44)
            .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private var recordButton: some View {
        Button {
            if engine.isRecording {
                engine.stopRecording()
            } else {
                engine.startRecording()
            }
        } label: {
            ZStack {
                Circle()
                    .stroke(Color.white, lineWidth: 4)
                    .frame(width: 76, height: 76)
                if engine.isRecording {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.red)
                        .frame(width: 32, height: 32)
                } else {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 62, height: 62)
                }
            }
        }
    }

    private func timeString(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
