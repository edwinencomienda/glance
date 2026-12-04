import SwiftUI

struct SwitcherView: View {
    let model: SwitcherModel

    var body: some View {
        let size = model.layout.panelSize
        // Tiles are placed by `SwitcherLayout.tileFrame` and keyed by window, so
        // when one is closed it fades out and the others slide into place.
        // Each `TileView` observes only its own `TileModel`, so selection, hover,
        // thumbnail and profile updates never re-evaluate this grid.
        ZStack(alignment: .topLeading) {
            ForEach(model.tiles) { tile in
                TileView(tile: tile)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
}

struct TileView: View {
    let tile: TileModel

    var body: some View {
        let window = tile.window
        let thumbSize = tile.thumbSize
        let selected = tile.selected
        VStack(spacing: 0) {
            thumbnail
                .frame(width: thumbSize.width, height: thumbSize.height)
                .overlay(alignment: .bottomTrailing) {
                    if let profile = tile.profile {
                        Text(profile)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.black)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 7))
                            .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                            .frame(maxWidth: thumbSize.width * 0.78, alignment: .trailing)
                            .alignmentGuide(.bottom) { $0[VerticalAlignment.center] }
                            .help(profile)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if !tile.iconsOnly, tile.image != nil, let icon = window.icon {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: tile.badgeSize, height: tile.badgeSize)
                            .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                            .offset(x: -4, y: 6)
                    }
                }

            if tile.titleHeight > 0 {
                Text(window.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary.opacity(selected ? 1 : 0.7))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: thumbSize.width, height: tile.titleHeight, alignment: .bottom)
            }
        }
        .padding(SwitcherLayout.tileInset)
        // Filled highlight plus a thick blue border (thin strokes smear on non-Retina).
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.primary.opacity(selected ? 0.11 : 0))
        }
        .overlay {
            // Blue border on the selected tile, alongside the grey fill.
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Brand.blue, lineWidth: 2.5)
                .opacity(selected ? 1 : 0)
                .animation(.easeOut(duration: 0.12), value: selected)
        }
        .overlay(alignment: .topTrailing) {
            if let button = tile.button {
                TileButton(state: button).padding(SwitcherLayout.buttonInset)
            }
        }
        .position(x: tile.frame.midX, y: tile.frame.midY)
    }

    @ViewBuilder private var thumbnail: some View {
        let window = tile.window
        let thumbSize = tile.thumbSize
        if tile.iconsOnly {
            if let icon = window.icon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: thumbSize.height, height: thumbSize.height)
                    .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
            }
        } else if window.isApp {
            // No window to capture: the app's icon on a dashed outline, so it reads
            // as "the app" rather than a thumbnail still loading.
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(.primary.opacity(0.18), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                .overlay {
                    if let icon = window.icon {
                        Image(nsImage: icon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: thumbSize.height * 0.6, height: thumbSize.height * 0.6)
                            .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
                    }
                }
        } else if let image = tile.image {
            Image(decorative: image, scale: 2)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
        } else {
            // Placeholder until the first capture lands (usually a few ms).
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(.primary.opacity(0.06))
                .overlay {
                    if let icon = window.icon {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: thumbSize.height * 0.42, height: thumbSize.height * 0.42)
                    }
                }
        }
    }
}

/// Round button in a hovered tile's corner: ✕ closes the window, or with the quit
/// modifier held, ⏻ quits the app. Its position matches `SwitcherLayout.buttonFrame`.
struct TileButton: View, Equatable {
    let state: TileButtonState

    var body: some View {
        let hot = state.hot, quit = state.quit
        Image(systemName: quit ? "power" : "xmark")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(.black)
            .frame(width: SwitcherLayout.buttonSize, height: SwitcherLayout.buttonSize)
            // White in both themes so it reads on any thumbnail; under the pointer
            // it grows slightly and lifts.
            .background { Circle().fill(.white) }
            .overlay { Circle().strokeBorder(.black.opacity(0.12), lineWidth: 0.5) }
            .shadow(color: .black.opacity(hot ? 0.4 : 0.25), radius: hot ? 3 : 2, y: 1)
            .scaleEffect(hot ? 1.1 : 1)
            .help(quit ? "Quit App" : "Close Window")
    }
}
