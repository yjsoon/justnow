import CoreGraphics
import SwiftUI

/// Draws a CGImage scaled into its frame. Uses a SwiftUI Canvas so no
/// NSViewRepresentable-driven intrinsic size can leak up the layout tree —
/// that feedback path grew the overlay unboundedly on macOS 26 when different
/// displays produced frames with different pixel dimensions.
private struct ScaledFrameImageView: View {
    let image: CGImage

    var body: some View {
        Canvas { context, size in
            let swiftUIImage = Image(decorative: image, scale: 1, orientation: .up)
            context.draw(swiftUIImage, in: CGRect(origin: .zero, size: size))
        }
    }
}

/// Orders frame loads so an older frame's render never replaces a newer
/// load's result, including a newer load that failed.
struct FramePresentationOrder {
    private var requested = 0
    private var presented = 0
    private var presentedIsPreview = false

    mutating func nextRequest() -> Int {
        requested += 1
        return requested
    }

    /// A newer load wins; within one load, a preview may replace the fallback.
    func accepts(_ sequence: Int, isPreview: Bool) -> Bool {
        sequence > presented || (isPreview && sequence == presented && !presentedIsPreview)
    }

    mutating func markPresented(_ sequence: Int, isPreview: Bool) {
        presented = sequence
        presentedIsPreview = isPreview
    }

    /// The failure state now owns the view, so nothing older or from the
    /// same load may draw over it.
    mutating func markFailed(_ sequence: Int) {
        presented = max(presented, sequence)
        presentedIsPreview = true
    }

    /// This load already drew a fallback or preview, so a later preview
    /// failure must keep those pixels.
    func hasPresented(_ sequence: Int) -> Bool {
        presented >= sequence
    }
}

struct FramePreviewView: View {
    let frame: StoredFrame
    let viewModel: OverlayViewModel
    let frameBuffer: FrameBuffer
    @Binding var textGrabBannerState: TextGrabBannerState

    @AppStorage(AppStorageKey.textGrabSoundEnabled) private var textGrabSoundEnabled: Bool = AppStorageDefault.textGrabSoundEnabled
    @Environment(\.displayScale) private var displayScale
    /// Display-sized preview of the frame; drawing it is a copy.
    @State private var image: CGImage?
    /// Full-resolution source for text grab, crops and OCR.
    @State private var fullImage: CGImage?
    @State private var availableSize: CGSize = .zero
    @State private var loadedFrameID: UUID?
    @State private var isLoading = false
    @State private var showsDeferredLoadOverlay = false
    @State private var loadFailed = false
    @State private var searchTextLayout: SearchTextLayout?
    @State private var loadOverlayTask: Task<Void, Never>?
    @State private var presentationOrder = FramePresentationOrder()

    private let loadIndicatorDelay: Duration = .milliseconds(140)
    /// Past this, today's lazily decoded full image stands in until the
    /// preview is ready (a typical 5K preview takes about 0.1 s).
    private let previewFallbackDelay: Duration = .milliseconds(200)

    private var shouldShowSearchHighlights: Bool {
        viewModel.isSearching && viewModel.hasSearchQuery
    }

    private var isShowingCurrentFrame: Bool {
        loadedFrameID == frame.id
    }

    /// The preview's backing pixels, so frames are decoded at the size drawn.
    private var fittingPixelSize: CGSize {
        CGSize(
            width: (availableSize.width * displayScale).rounded(.down),
            height: (availableSize.height * displayScale).rounded(.down)
        )
    }

    private struct ImageLoadKey: Equatable {
        let frameID: UUID
        let fittingPixelSize: CGSize
    }

    private var searchHighlightLoadKey: String {
        "\(frame.id.uuidString)|\(shouldShowSearchHighlights)|\(isShowingCurrentFrame ? "ready" : "pending")"
    }

    var body: some View {
        Group {
            if let image = image {
                GeometryReader { proxy in
                    let fitted = fittedSize(for: image, in: proxy.size)
                    ScaledFrameImageView(image: image)
                        .frame(width: fitted.width, height: fitted.height)
                        .overlay {
                            if isShowingCurrentFrame, shouldShowSearchHighlights, let searchTextLayout {
                                SearchHighlightOverlay(
                                    image: image,
                                    layout: searchTextLayout,
                                    query: viewModel.searchQuery
                                )
                                .id("\(frame.id)|\(viewModel.searchQuery)")
                                .allowsHitTesting(false)
                            }
                        }
                        .overlay {
                            if isShowingCurrentFrame {
                                TextGrabSelectionOverlay(
                                    image: image,
                                    loadSourceImage: loadSourceImageForGrab,
                                    viewModel: viewModel,
                                    soundEnabled: textGrabSoundEnabled,
                                    bannerState: $textGrabBannerState
                                )
                                .id(frame.id)
                            }
                        }
                        .overlay {
                            if showsDeferredLoadOverlay && isLoading && !isShowingCurrentFrame {
                                Rectangle()
                                    .fill(.black.opacity(0.045))
                            }
                        }
                        .clipShape(.rect(cornerRadius: 16))
                        .shadow(color: .black.opacity(0.5), radius: 30)
                        .frame(width: proxy.size.width, height: proxy.size.height, alignment: .center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                RoundedRectangle(cornerRadius: 16)
                    .fill(.white.opacity(0.05))
                    .aspectRatio(16/10, contentMode: .fit)
                    .overlay {
                        if isLoading {
                            ProgressView()
                                .progressViewStyle(.circular)
                                .tint(.white)
                        } else if loadFailed {
                            VStack(spacing: 8) {
                                Image(systemName: "photo.badge.exclamationmark")
                                    .font(.title)
                                Text("Frame removed")
                                    .font(.caption)
                            }
                            .foregroundStyle(.white.opacity(0.3))
                        }
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { availableSize = $0 }
        .task(id: ImageLoadKey(frameID: frame.id, fittingPixelSize: fittingPixelSize)) {
            // Wait for layout; the size change restarts this task.
            guard fittingPixelSize.width >= 1, fittingPixelSize.height >= 1 else { return }
            loadOverlayTask?.cancel()
            loadOverlayTask = nil
            isLoading = true
            showsDeferredLoadOverlay = false
            loadFailed = false
            textGrabBannerState = .hint

            if image != nil {
                loadOverlayTask = Task {
                    try? await Task.sleep(for: loadIndicatorDelay)
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        if isLoading && !isShowingCurrentFrame {
                            showsDeferredLoadOverlay = true
                        }
                    }
                }
            }

            let sequence = presentationOrder.nextRequest()
            let buffer = frameBuffer
            let frame = frame
            let size = fittingPixelSize
            let fallbackDelay = previewFallbackDelay
            // Unstructured, so a render already under way still lands after the
            // selection moves on: a fast scrub shows the newest finished frame
            // instead of holding. Cancelling drops a render that hasn't started.
            let previewTask = Task { @MainActor in
                let preview = try await buffer.getPreviewImage(for: frame, fittingPixelSize: size)
                if presentationOrder.accepts(sequence, isPreview: true) {
                    present(preview, for: frame, sequence: sequence, isPreview: true)
                }
            }
            // A late preview falls back to drawing the lazily decoded source.
            let fallbackTask = Task { @MainActor in
                try await Task.sleep(for: fallbackDelay)
                let source = try await buffer.getFullImage(for: frame)
                guard !Task.isCancelled, presentationOrder.accepts(sequence, isPreview: false) else { return }
                present(source, for: frame, sequence: sequence, isPreview: false)
                fullImage = source
            }
            let result = await withTaskCancellationHandler {
                await previewTask.result
            } onCancel: {
                previewTask.cancel()
                fallbackTask.cancel()
            }
            fallbackTask.cancel()
            // A cancelled load resumes only after its render ends, by which time
            // the next load owns the timer and the shared state.
            guard !Task.isCancelled else { return }
            if case .failure(let error) = result {
                loadOverlayTask?.cancel()
                loadOverlayTask = nil
                // Invalidation (such as memory pressure) cancels the shared
                // render without retrying it; draw the source as before.
                let source = error is CancellationError
                    ? try? await buffer.getFullImage(for: frame)
                    : nil
                guard !Task.isCancelled else { return }
                if let source {
                    if presentationOrder.accepts(sequence, isPreview: false) {
                        present(source, for: frame, sequence: sequence, isPreview: false)
                    }
                    if loadedFrameID == frame.id { fullImage = source }
                } else if !presentationOrder.hasPresented(sequence) {
                    presentationOrder.markFailed(sequence)
                    image = nil
                    fullImage = nil
                    loadedFrameID = nil
                    loadFailed = true
                    viewModel.setPresentedFrame(nil)
                }
            }
            loadOverlayTask?.cancel()
            loadOverlayTask = nil

            guard !Task.isCancelled else { return }
            isLoading = false
            showsDeferredLoadOverlay = false
            viewModel.setPreviewFittingPixelSize(fittingPixelSize)

            guard loadedFrameID == frame.id, fullImage == nil,
                  let source = try? await frameBuffer.getFullImage(for: frame),
                  !Task.isCancelled else { return }
            fullImage = source
        }
        .task(id: searchHighlightLoadKey) {
            guard shouldShowSearchHighlights, isShowingCurrentFrame, image != nil else {
                searchTextLayout = nil
                return
            }

            let layout = await frameBuffer.getSearchLayout(for: frame, image: fullImage)
            guard !Task.isCancelled else { return }
            searchTextLayout = layout
        }
    }

    /// Text grab and region crops use source pixels. The view preloads them,
    /// but a failed or late preload is retried here when the user drags.
    private func loadSourceImageForGrab() async -> CGImage? {
        let frame = frame
        if loadedFrameID == frame.id, let fullImage { return fullImage }
        guard let source = try? await frameBuffer.getFullImage(for: frame) else { return nil }
        if loadedFrameID == frame.id { fullImage = source }
        return source
    }

    private func present(_ loadedImage: CGImage, for frame: StoredFrame, sequence: Int, isPreview: Bool) {
        presentationOrder.markPresented(sequence, isPreview: isPreview)
        image = loadedImage
        if loadedFrameID != frame.id {
            fullImage = nil
        }
        loadedFrameID = frame.id
        viewModel.setPresentedFrame(frame)
    }

    private func fittedSize(for image: CGImage, in available: CGSize) -> CGSize {
        guard available.width > 0, available.height > 0 else { return .zero }
        let aspect = max(1, CGFloat(image.width)) / max(1, CGFloat(image.height))
        let fitted: CGSize
        if available.width / available.height > aspect {
            let height = available.height
            fitted = CGSize(width: height * aspect, height: height)
        } else {
            let width = available.width
            fitted = CGSize(width: width, height: width / aspect)
        }
        // A preview decoded for this size draws 1:1 only at its exact pixel
        // size; fitting can differ by a rounding pixel, which would resample.
        let exact = CGSize(width: CGFloat(image.width) / displayScale, height: CGFloat(image.height) / displayScale)
        if abs(exact.width - fitted.width) < 1, abs(exact.height - fitted.height) < 1 {
            return exact
        }
        return fitted
    }
}

private struct SearchHighlightOverlay: View {
    let image: CGImage
    let layout: SearchTextLayout
    let query: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var reveal: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            let displayedSize = proxy.size
            let displayedImageRect =
                TextGrabGeometry.displayedImageRect(
                    for: CGSize(width: image.width, height: image.height),
                    fittedWithin: displayedSize
                ) ?? CGRect(origin: .zero, size: displayedSize)
            let highlightRects = layout.highlightRects(matching: query)

            ZStack(alignment: .topLeading) {
                ForEach(Array(highlightRects.enumerated()), id: \.offset) { _, normalisedRect in
                    let displayedRect = TextGrabGeometry.paddedDisplayedRect(
                        forNormalisedImageRect: normalisedRect,
                        displayedImageRect: displayedImageRect,
                        padding: 3
                    )

                    if displayedRect.width > 0, displayedRect.height > 0 {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.yellow.opacity(0.16))
                            .overlay(alignment: .bottom) {
                                SearchMatchUnderline()
                                    .trim(from: 0, to: reduceMotion ? 1 : reveal)
                                    .stroke(
                                        Color(red: 1, green: 0.76, blue: 0.16),
                                        style: StrokeStyle(lineWidth: 2, lineCap: .round)
                                    )
                                    .shadow(color: .black.opacity(0.65), radius: 0.5, y: 0.5)
                                    .frame(height: 3)
                                    .padding(.horizontal, 1)
                                    .padding(.bottom, 1)
                            }
                            .frame(width: displayedRect.width, height: displayedRect.height)
                            .offset(x: displayedRect.minX, y: displayedRect.minY)
                    }
                }
            }
        }
        .accessibilityHidden(true)
        .onAppear {
            // A single draw-on catches the eye without moving while the user
            // reads. Reduced Motion gets the complete underline immediately.
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.55)) {
                reveal = 1
            }
        }
    }
}

private struct SearchMatchUnderline: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        var x = rect.minX
        var bendsDown = true
        while x < rect.maxX {
            let endX = min(x + 4, rect.maxX)
            path.addQuadCurve(
                to: CGPoint(x: endX, y: rect.midY),
                control: CGPoint(x: (x + endX) / 2, y: bendsDown ? rect.maxY : rect.minY)
            )
            bendsDown.toggle()
            x = endX
        }
        return path
    }
}
