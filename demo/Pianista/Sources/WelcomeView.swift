import SwiftUI

/// 启动欢迎页：一眼让用户知道"选模式 + 选曲目 + 点开始"。
/// 选完后回调 onStart 把模式 + 曲目交给 ContentView 进入练习界面。
struct WelcomeView: View {
    @ObservedObject var songStore: SongStore

    @Binding var selectedMode: AppMode
    @Binding var selectedSong: Song?

    let onStart: () -> Void

    @State private var titleBounce = false

    var body: some View {
        ZStack {
            CandyBackground()

            GeometryReader { geo in
                let isWide = geo.size.width > geo.size.height
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        header
                        modeSection
                        songSection
                        startButton
                    }
                    .padding(.horizontal, isWide ? 56 : 24)
                    .padding(.vertical, 36)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                Image(systemName: "pianokeys")
                    .font(.system(size: 30, weight: .black))
                    .foregroundStyle(.white)
                    .frame(width: 60, height: 60)
                    .background(Circle().fill(Candy.grape))
                    .overlay(Circle().stroke(Candy.ink, lineWidth: Candy.stroke))
                    .stickerShadow()
                    .rotationEffect(.degrees(titleBounce ? -6 : 6))
                    .animation(.spring(response: 0.6, dampingFraction: 0.5)
                        .repeatForever(autoreverses: true), value: titleBounce)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pianista")
                        .font(.candy(46, .black))
                        .foregroundStyle(Candy.ink)
                    Text("跟着糖果光柱，自己学钢琴")
                        .font(.candy(15, .bold))
                        .foregroundStyle(Candy.ink.opacity(0.6))
                }
            }
            .onAppear { titleBounce = true }

            HStack(spacing: 8) {
                stepDot(number: "1", text: "选模式", tint: Candy.peach)
                arrow
                stepDot(number: "2", text: "选曲目", tint: Candy.lemon)
                arrow
                stepDot(number: "3", text: "开始玩", tint: Candy.mint)
            }
            .padding(.top, 4)
        }
    }

    private var arrow: some View {
        Image(systemName: "arrow.right")
            .font(.system(size: 12, weight: .black))
            .foregroundStyle(Candy.ink.opacity(0.4))
    }

    private func stepDot(number: String, text: String, tint: Color) -> some View {
        HStack(spacing: 6) {
            Text(number)
                .font(.candy(13, .black))
                .frame(width: 24, height: 24)
                .background(Circle().fill(tint))
                .overlay(Circle().stroke(Candy.ink, lineWidth: 2))
                .foregroundStyle(.white)
            Text(text)
                .font(.candy(13, .bold))
                .foregroundStyle(Candy.ink.opacity(0.8))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .candyCard(fill: .white, radius: 14, shadow: false)
    }

    // MARK: - 模式选择

    private var modeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("练习模式", subtitle: "用哪种方式玩？")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    flatSimCard
                    arSimCard
                    arRealCard
                }
                VStack(spacing: 14) {
                    flatSimCard
                    arSimCard
                    arRealCard
                }
            }
        }
    }

    private var flatSimCard: some View {
        modeCard(mode: .flatSim,
                 icon: "rectangle.on.rectangle",
                 title: "平面模拟",
                 subtitle: "2D 音游 · 屏幕即琴键",
                 tag: "推荐 · 最快上手",
                 tint: Candy.sky)
    }

    private var arSimCard: some View {
        modeCard(mode: .arSim,
                 icon: "cube.transparent",
                 title: "AR 模拟",
                 subtitle: "3D 房间背景 · 模拟摄像头视角",
                 tag: "无需真琴 · 体验 AR",
                 tint: Candy.grape)
    }

    private var arRealCard: some View {
        modeCard(mode: .arReal,
                 icon: "arkit",
                 title: "AR 实景",
                 subtitle: "iPad 对准真琴 · AI 识别琴键",
                 tag: "需要真实电子琴",
                 tint: Candy.peach)
    }

    private func modeCard(mode: AppMode,
                          icon: String,
                          title: String,
                          subtitle: String,
                          tag: String,
                          tint: Color) -> some View {
        let isSelected = selectedMode == mode
        return Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.6)) { selectedMode = mode }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: icon)
                        .font(.system(size: 24, weight: .black))
                        .foregroundStyle(.white)
                        .frame(width: 50, height: 50)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(tint))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Candy.ink, lineWidth: 2.5))
                    Spacer()
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 16, weight: .black))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(Candy.leaf))
                            .overlay(Circle().stroke(Candy.ink, lineWidth: 2.5))
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                Text(title)
                    .font(.candy(20, .black))
                    .foregroundStyle(Candy.ink)
                Text(subtitle)
                    .font(.candy(13, .medium))
                    .foregroundStyle(Candy.ink.opacity(0.6))
                Text(tag)
                    .font(.candy(11, .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(tint))
                    .overlay(Capsule().stroke(Candy.ink, lineWidth: 2))
                    .padding(.top, 2)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .candyCard(fill: isSelected ? tint.opacity(0.22) : .white,
                       radius: Candy.radius)
            .scaleEffect(isSelected ? 1.0 : 0.97)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 曲目选择

    private var songSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("选一首曲子", subtitle: "按难度分组 · 共 \(songStore.songs.count) 首")
            ForEach(Difficulty.allCases) { difficulty in
                difficultyGroup(difficulty)
            }
        }
    }

    @ViewBuilder
    private func difficultyGroup(_ difficulty: Difficulty) -> some View {
        let songs = songStore.songs.filter { $0.difficulty == difficulty }
        if !songs.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(difficulty.color)
                    Text(difficulty.rawValue)
                        .font(.candy(14, .black))
                        .foregroundStyle(.white)
                    Text("\(songs.count) 首")
                        .font(.candy(11, .bold))
                        .foregroundStyle(.white.opacity(0.9))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Capsule().fill(Candy.difficulty(difficulty)))
                .overlay(Capsule().stroke(Candy.ink, lineWidth: 2))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(songs) { song in
                            songCard(song)
                        }
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 2)
                }
            }
        }
    }

    private func songCard(_ song: Song) -> some View {
        let isSelected = selectedSong?.id == song.id
        let tint = Candy.difficulty(song.difficulty)
        return Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.6)) { selectedSong = song }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(song.difficulty.color)
                        .font(.system(size: 20))
                    Spacer()
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .black))
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(Circle().fill(Candy.leaf))
                            .overlay(Circle().stroke(Candy.ink, lineWidth: 2))
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                Text(song.title)
                    .font(.candy(17, .black))
                    .foregroundStyle(Candy.ink)
                    .lineLimit(1)
                Text(song.subtitle)
                    .font(.candy(11, .medium))
                    .foregroundStyle(Candy.ink.opacity(0.55))
                    .lineLimit(2)
                    .frame(height: 30, alignment: .top)
                HStack(spacing: 5) {
                    Image(systemName: "metronome.fill")
                        .font(.system(size: 10, weight: .bold))
                    Text("\(Int(song.bpm)) BPM")
                        .font(.candy(11, .bold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(tint))
                .overlay(Capsule().stroke(Candy.ink, lineWidth: 1.5))
            }
            .padding(14)
            .frame(width: 180, alignment: .leading)
            .candyCard(fill: isSelected ? tint.opacity(0.22) : .white,
                       radius: Candy.radiusSmall)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 开始按钮

    private var startButton: some View {
        VStack(spacing: 10) {
            Button {
                onStart()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 18, weight: .black))
                    Text("开始练习")
                        .font(.candy(22, .black))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            }
            .buttonStyle(.candy(selectedSong == nil ? Color.gray.opacity(0.5) : Candy.peach,
                                radius: Candy.radius))
            .disabled(selectedSong == nil)

            if selectedSong == nil {
                hintPill("先选一首曲子吧～", tint: Candy.lemon)
            } else if let s = selectedSong {
                hintPill("即将用「\(modeName(selectedMode))」玩 \(s.title)", tint: Candy.mint)
            }
        }
        .padding(.top, 6)
    }

    private func hintPill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.candy(13, .bold))
            .foregroundStyle(Candy.ink.opacity(0.75))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Capsule().fill(tint.opacity(0.3)))
            .overlay(Capsule().stroke(Candy.ink.opacity(0.3), lineWidth: 1.5))
    }

    private func modeName(_ mode: AppMode) -> String {
        switch mode {
        case .flatSim: return "平面模拟"
        case .arSim:   return "AR 模拟"
        case .arReal:  return "AR 实景"
        }
    }

    // MARK: - 小工具

    private func sectionTitle(_ title: String, subtitle: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title)
                .font(.candy(24, .black))
                .foregroundStyle(Candy.ink)
            Text(subtitle)
                .font(.candy(13, .medium))
                .foregroundStyle(Candy.ink.opacity(0.5))
        }
    }
}
