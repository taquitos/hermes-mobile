import HermesKit
import SwiftUI

/// The message composer: a growing text field above a toolbar row with a model/reasoning
/// chip (tappable → picker), a voice button, and a send/interrupt button in the Hermes
/// brand colour. While recording (#7) the field is replaced by a live waveform, elapsed
/// time, and cancel/stop controls.
struct ComposerView: View {
  @Binding var text: String
  @State private var approvalModeMenuPresented = false
  let isSending: Bool
  let canSend: Bool
  /// Mid-turn queueability (#66, `ChatFeature.State.canQueue`): true when the composer
  /// holds content that a mid-turn send would QUEUE. Drives the Stop→send swap — the red
  /// Stop shows only while sending with nothing queueable, so typing brings the send
  /// arrow back (and a blocking card, which suppresses queuing, brings Stop back).
  /// Defaulted so the snapshot call sites stay unchanged.
  var canQueue: Bool = false
  let model: String?
  let reasoningEffort: String?
  /// Context-window usage (#4): a compact gauge beside the model chip. Hidden when nil or
  /// when the usage has no usable label.
  var usage: Usage? = nil
  /// Profile-scoped approval policy shown by the lightning menu. `nil` means the gateway has
  /// not confirmed a recognized policy on desktop contract 3+, so the control stays hidden.
  var approvalMode: ApprovalMode? = nil
  var approvalModePending: Bool = false
  /// Voice-input state (#7): drives whether the composer shows text entry or the recorder.
  var recording: ChatFeature.State.RecordingState = .idle
  var waveformLevels: [Float] = []
  var recordingSeconds: Int = 0
  /// Attachments (#8): hide the attach control when the agent can't accept uploads.
  var attachmentsSupported: Bool = true
  var attachments: [ComposerAttachment] = []
  /// Identity of the blocking card standing over the chat, if any — raising one hands the
  /// keyboard back so the card gets the fixed region (#65). See
  /// `ComposerTextView.blockingCardToken`. The composer is **not** disabled: only Send is
  /// (`canSend` is false while a card stands), so the field stays available for a draft.
  var blockingCardToken: Int? = nil
  /// New-chat focus (#187): `ChatFeature.State.composerFocusToken` — the field takes focus
  /// once per value. See `ComposerTextView.focusRequestToken`.
  var focusRequestToken: Int? = nil
  /// The field acted on `focusRequestToken` (→ `composerFocusRequestHandled(token:)`).
  var onFocusRequestHandled: (Int) -> Void = { _ in }
  /// Read replies aloud (#74): the device-local auto-speak toggle's current value, and
  /// whether to offer it at all (`ChatFeature.State.ttsSupported` — hidden once the agent
  /// answers `speak` with a missing-endpoint verdict). Desktop keeps the toggle in its voice
  /// menu; the phone's mic is a direct button, so it is a standalone composer control.
  var autoSpeak: Bool = false
  var showsAutoSpeak: Bool = true
  let onModelTap: () -> Void
  var onApprovalModeSelected: (ApprovalMode) -> Void = { _ in }
  let onSend: () -> Void
  let onInterrupt: () -> Void
  var onVoiceTap: () -> Void = {}
  var onToggleAutoSpeak: () -> Void = {}
  var onCancelRecording: () -> Void = {}
  var onAttachPhotos: () -> Void = {}
  var onAttachCamera: () -> Void = {}
  var onAttachFiles: () -> Void = {}
  var onRemoveAttachment: (ComposerAttachment.ID) -> Void = { _ in }
  /// A paste has been claimed and its providers are loading (#54) — fires before
  /// `onPasteImages` so the reducer can hold Send down for the async window.
  var onPasteBegan: () -> Void = {}
  /// Images pasted into the input itself (#54) — the fourth attachment source, already
  /// loaded by `ComposerTextView`'s coordinator. Defaulted so the snapshot call sites (which
  /// never paste) stay unchanged.
  var onPasteImages: (PickedBatch) -> Void = { _ in }

  /// Reserve enough space to recognize the model before showing the reasoning level beside it.
  @ScaledMetric(relativeTo: .footnote) private var modelLabelFloor: CGFloat = 48

  var body: some View {
    Group {
      if recording.isBusy {
        recordingBar
      } else {
        textComposer
      }
    }
    .padding(12)
    .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 22))
    .padding(.horizontal)
    .padding(.vertical, 8)
  }

  private var textComposer: some View {
    VStack(spacing: 10) {
      if !attachments.isEmpty { attachmentChips }
      // A `UITextView`-backed field rather than `TextField(axis: .vertical)`: only UIKit
      // exposes the paste hooks an image paste needs (#54). Placeholder and 1–6 line growth are
      // parity with what it replaced (all defaulted on the type); Return inserts a newline and
      // `sendButton` is the only way to submit (#70).
      ComposerTextView(
        text: $text,
        // Same capability gate as the paperclip: no Paste offer for an image-only clipboard
        // when the agent can't accept uploads.
        attachmentsSupported: attachmentsSupported,
        blockingCardToken: blockingCardToken,
        focusRequestToken: focusRequestToken,
        onFocusRequestHandled: onFocusRequestHandled,
        onPasteBegan: onPasteBegan,
        onPasteImages: onPasteImages
      )

      ComposerToolbarLayout {
        HStack(spacing: 12) {
          // The chip claims its width before the ring, so the model name shows in full when
          // there's room (it truncated even with space to spare otherwise).
          modelChip
            .layoutPriority(1)
          if let usage { ContextUsageRing(usage: usage) }
        }
        HStack(spacing: buttonSpacing) { composerButtons }
      }
    }
  }

  // The ring and all five actions together leave very little room on a narrow phone.
  // Keep the button images at their usual size and reclaim space between them.
  private var buttonSpacing: CGFloat {
    usage?.tokenLabel != nil && approvalMode != nil && showsAutoSpeak && attachmentsSupported ? 8 : 12
  }

  // Limit growth on the toolbar icons so all five actions fit with the ring at 320 points.
  // The attachment menu, approval popover and message field keep the user's text size.
  @ViewBuilder
  private var composerButtons: some View {
    if approvalMode != nil { approvalModeButton }
    if showsAutoSpeak { autoSpeakButton }
    if attachmentsSupported { attachButton }
    voiceButton
    sendButton
  }

  private var attachmentChips: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        ForEach(attachments) { attachment in
          AttachmentChip(attachment: attachment) { onRemoveAttachment(attachment.id) }
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var attachButton: some View {
    Menu {
      Button { onAttachPhotos() } label: { Label("Photo Library", systemImage: "photo.on.rectangle") }
      Button { onAttachCamera() } label: { Label("Camera", systemImage: "camera") }
      Button { onAttachFiles() } label: { Label("Files", systemImage: "folder") }
    } label: {
      Image(systemName: "paperclip")
        .font(.title3)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .foregroundStyle(.secondary)
    }
    // Menu tints its label with the accent by default; pin it to match the mic button.
    .tint(.secondary)
    .accessibilityLabel("Add attachment")
  }

  /// The "Read replies aloud" toggle (#74) — desktop's Volume2 / VolumeX pair, lit in the
  /// accent while on. The label names the action a tap performs, as desktop's does.
  private var autoSpeakButton: some View {
    Button(action: onToggleAutoSpeak) {
      // Both glyphs are laid out and only one is visible: the button keeps the wider glyph's
      // width in either state, so a tap never reflows (re-truncates) the model chip beside it.
      ZStack {
        Image(systemName: "speaker.wave.2.fill").opacity(autoSpeak ? 1 : 0)
        Image(systemName: "speaker.slash").opacity(autoSpeak ? 0 : 1)
      }
      .font(.title3)
      .dynamicTypeSize(...DynamicTypeSize.xLarge)
    }
    .foregroundStyle(autoSpeak ? AnyShapeStyle(Color.hermesAccent) : AnyShapeStyle(.secondary))
    .accessibilityLabel(autoSpeak ? "Stop reading replies aloud" : "Read replies aloud")
    .accessibilityAddTraits(autoSpeak ? .isSelected : [])
  }

  @ViewBuilder
  private var recordingBar: some View {
    if recording == .transcribing {
      HStack(spacing: 10) {
        ProgressView().controlSize(.small)
        Text("Transcribing…").font(.callout).foregroundStyle(.secondary)
        Spacer()
      }
      .frame(minHeight: 40)
    } else {
      HStack(spacing: 12) {
        Button(action: onCancelRecording) {
          Image(systemName: "xmark").font(.body.weight(.semibold))
        }
        .foregroundStyle(.secondary)
        .accessibilityLabel("Cancel recording")

        RecordingWaveform(levels: waveformLevels)

        Text(Self.elapsed(recordingSeconds))
          .font(.callout.monospacedDigit())
          .foregroundStyle(.secondary)

        Button(action: onVoiceTap) {
          Image(systemName: "stop.circle.fill").font(.title)
        }
        .foregroundStyle(Color.hermesAccent)
        .accessibilityLabel("Stop and transcribe")
      }
      .frame(minHeight: 40)
    }
  }

  /// `m:ss` elapsed-time readout for the recorder.
  static func elapsed(_ seconds: Int) -> String {
    String(format: "%d:%02d", seconds / 60, seconds % 60)
  }

  private var modelChip: some View {
    Button(action: onModelTap) {
      HStack(spacing: 5) {
        ModelLabelLayout(nameFloor: modelLabelFloor) {
          Text(modelLabel)
          if let effort = reasoningEffort, !effort.isEmpty {
            HStack(spacing: 5) {
              Text("·").foregroundStyle(.tertiary)
              Text(effort)
            }
            .fixedSize()
            .frame(minWidth: 0, maxWidth: .infinity)
            .clipped()
          }
        }
        Image(systemName: "chevron.up.chevron.down").font(.caption2)
          .fixedSize()
      }
      .lineLimit(1)
      .font(.footnote.weight(.medium))
      .dynamicTypeSize(...DynamicTypeSize.xxLarge)
      .foregroundStyle(.secondary)
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .background(.quaternary, in: Capsule())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(Text(modelLabel))
    .accessibilityValue(Text(reasoningEffort ?? ""))
  }

  private var approvalModeButton: some View {
    Button {
      approvalModeMenuPresented.toggle()
    } label: {
      Image(systemName: approvalMode == .off ? "bolt.fill" : "bolt")
        .font(.title3)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .foregroundStyle(approvalMode == .off ? Color.hermesAccent : .secondary)
    }
    .buttonStyle(.plain)
    .popover(isPresented: $approvalModeMenuPresented, attachmentAnchor: .point(.top), arrowEdge: .bottom) {
      ApprovalModePopover(
        selectedMode: approvalMode,
        isPending: approvalModePending,
        onSelect: { mode in
          onApprovalModeSelected(mode)
          approvalModeMenuPresented = false
        }
      )
      .presentationCompactAdaptation(.popover)
    }
    .accessibilityLabel("Approval mode")
    .accessibilityValue(approvalMode?.title ?? "Loading")
  }

  private var voiceButton: some View {
    Button(action: onVoiceTap) {
      Image(systemName: "mic.fill")
        .font(.title3)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
    }
    .foregroundStyle(.secondary)
  }

  @ViewBuilder
  private var sendButton: some View {
    if isSending, !canQueue {
      // Mid-turn with nothing queueable: Stop. Clearing the composer always brings this
      // back, so interrupt stays reachable while a draft is parked in the field.
      Button(action: onInterrupt) {
        Image(systemName: "stop.circle.fill").font(.title)
          .dynamicTypeSize(...DynamicTypeSize.xLarge)
      }
      .foregroundStyle(.red)
      .accessibilityLabel("Stop")
    } else {
      // Idle send — or, mid-turn, the same arrow now QUEUES the draft (#66); the reducer
      // branches on `isSending`/`slashExecInFlight`, the view just submits.
      Button(action: onSend) {
        Image(systemName: "arrow.up.circle.fill").font(.title)
          .dynamicTypeSize(...DynamicTypeSize.xLarge)
      }
      .foregroundStyle(Color.hermesAccent)
      .disabled(!(canSend || canQueue))
      .accessibilityLabel(canQueue ? "Queue message" : "Send")
    }
  }

  private var modelLabel: String {
    if let model, !model.isEmpty { return model }
    return "Model"
  }
}

/// Keep the model picker, usage ring and actions on one line. The buttons keep their size.
/// On narrow phones, reduce the space between the groups before shortening the picker label.
/// Measuring one set of controls avoids rebuilding the toolbar during keyboard layout.
private struct ComposerToolbarLayout: Layout {
  private let preferredGap: CGFloat = 32
  private let minimumGap: CGFloat = 8

  private func chipProposal(width: CGFloat, chip: CGSize, buttons: CGSize) -> ProposedViewSize {
    let available = width - buttons.width
    let gap = min(preferredGap, max(minimumGap, available - chip.width))
    return ProposedViewSize(width: max(0, available - gap), height: nil)
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard subviews.count == 2 else { return .zero }
    let buttons = subviews[1].sizeThatFits(.unspecified)
    let ideal = subviews[0].sizeThatFits(.unspecified)
    let width = proposal.width ?? ideal.width + preferredGap + buttons.width
    let chip = subviews[0].sizeThatFits(chipProposal(width: width, chip: ideal, buttons: buttons))
    return CGSize(width: width, height: max(chip.height, buttons.height))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    guard subviews.count == 2 else { return }
    let buttons = subviews[1].sizeThatFits(.unspecified)
    let ideal = subviews[0].sizeThatFits(.unspecified)
    subviews[0].place(
      at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
      proposal: chipProposal(width: bounds.width, chip: ideal, buttons: buttons))
    subviews[1].place(
      at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing,
      proposal: ProposedViewSize(buttons))
  }
}

/// The picker shows the reasoning level only when the whole level and a useful part of
/// the model name fit. An ideal width request reserves that much space. A real width lets
/// the name use the rest of the row. Keeping a single label avoids switching views while
/// the keyboard and approval cards resize the chat.
private struct ModelLabelLayout: Layout {
  let nameFloor: CGFloat
  private let spacing: CGFloat = 5

  private func effortWidth(in width: CGFloat, subviews: Subviews) -> CGFloat {
    guard subviews.count == 2 else { return 0 }
    let effort = subviews[1].sizeThatFits(.unspecified).width
    let minimum = min(nameFloor, subviews[0].sizeThatFits(.unspecified).width)
    return width >= minimum + spacing + effort ? spacing + effort : 0
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let name = subviews.first else { return .zero }
    let effort = effortWidth(in: proposal.width ?? .infinity, subviews: subviews)
    let available = proposal.width.map { max(0, $0 - effort) }
    let size = name.sizeThatFits(ProposedViewSize(width: available, height: nil))
    let width = available == nil ? min(size.width, nameFloor) : size.width
    return CGSize(width: width + effort, height: size.height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    guard let name = subviews.first else { return }
    let effort = effortWidth(in: proposal.width ?? bounds.width, subviews: subviews)
    name.place(
      at: bounds.origin,
      proposal: ProposedViewSize(width: max(0, bounds.width - effort), height: bounds.height))
    if subviews.count == 2 {
      subviews[1].place(
        at: CGPoint(x: bounds.maxX, y: bounds.minY), anchor: .topTrailing,
        proposal: ProposedViewSize(width: max(0, effort - spacing), height: bounds.height))
    }
  }
}

/// Scrollable approval policy picker; the system popover supplies its glass background.
struct ApprovalModePopover: View {
  let selectedMode: ApprovalMode?
  let isPending: Bool
  let onSelect: (ApprovalMode) -> Void

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        Text("Approval mode")
          .font(.headline)
          .foregroundStyle(.primary)
          .padding(.horizontal, 24)
          .padding(.top, 18)
          .padding(.bottom, 8)
        Text("Applies to every chat in this profile, including CLI, Telegram and cron.")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 24)
          .padding(.bottom, 16)

        Divider()

        ForEach(ApprovalMode.allCases, id: \.self) { mode in
          Button { onSelect(mode) } label: {
            HStack(alignment: .top, spacing: 12) {
              VStack(alignment: .leading, spacing: 3) {
                Text(mode.title)
                  .font(.body.weight(.medium))
                  .foregroundStyle(.primary)
                Text(mode.detail)
                  .font(.footnote)
                  .foregroundStyle(.secondary)
                  .fixedSize(horizontal: false, vertical: true)
              }
              Spacer(minLength: 8)
              if selectedMode == mode {
                Image(systemName: "checkmark")
                  .font(.body.weight(.semibold))
                  .foregroundStyle(.primary)
                  .padding(.top, 1)
                  .accessibilityHidden(true)
              }
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
          }
          .buttonStyle(.plain)
          .accessibilityElement(children: .combine)
          .accessibilityAddTraits(selectedMode == mode ? .isSelected : [])
          .disabled(isPending)
        }
      }
    }
    .scrollBounceBehavior(.basedOnSize)
    .frame(minWidth: 280, maxWidth: 340, maxHeight: 600)
  }
}

/// Live amplitude bars for the active voice recording (#7). Newest sample is on the
/// right; bars grow from the vertical center. Honors reduce-motion (no height animation).
struct RecordingWaveform: View {
  let levels: [Float]

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    GeometryReader { geo in
      HStack(alignment: .center, spacing: 2) {
        ForEach(Array(levels.enumerated()), id: \.offset) { _, level in
          Capsule()
            .fill(Color.hermesAccent.opacity(0.85))
            .frame(width: 2.5, height: barHeight(level, in: geo.size.height))
        }
        Spacer(minLength: 0)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
      .animation(reduceMotion ? nil : .linear(duration: 0.1), value: levels)
    }
    .frame(height: 28)
    .accessibilityHidden(true)
  }

  private func barHeight(_ level: Float, in height: CGFloat) -> CGFloat {
    max(3, CGFloat(min(max(level, 0), 1)) * height)
  }
}

/// A staged attachment shown above the composer input (#8): image thumbnail or a
/// file/PDF glyph, the filename, and an upload-state indicator (spinner / error) or a
/// remove button.
struct AttachmentChip: View {
  let attachment: ComposerAttachment
  let onRemove: () -> Void

  var body: some View {
    HStack(spacing: 6) {
      thumbnail
      Text(attachment.filename)
        .font(.caption)
        .lineLimit(1)
        .truncationMode(.middle)
        .frame(maxWidth: 120, alignment: .leading)
      trailing
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 6)
    .background(.quaternary, in: .rect(cornerRadius: 10))
  }

  @ViewBuilder private var thumbnail: some View {
    switch attachment.kind {
    case .image:
      if let image = UIImage(data: attachment.data) {
        Image(uiImage: image)
          .resizable()
          .scaledToFill()
          .frame(width: 28, height: 28)
          .clipShape(.rect(cornerRadius: 5))
      } else {
        glyph("photo")
      }
    case .pdf:
      glyph("doc.richtext")
    case .file:
      glyph("doc")
    }
  }

  private func glyph(_ name: String) -> some View {
    Image(systemName: name)
      .font(.title3)
      .foregroundStyle(.secondary)
      .frame(width: 28, height: 28)
  }

  @ViewBuilder private var trailing: some View {
    switch attachment.uploadState {
    case .uploading:
      ProgressView().controlSize(.mini)
    case .failed:
      HStack(spacing: 4) {
        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        removeButton
      }
      .font(.caption)
    case .pending, .uploaded:
      removeButton
    }
  }

  private var removeButton: some View {
    Button(action: onRemove) {
      Image(systemName: "xmark.circle.fill").font(.caption)
    }
    .buttonStyle(.plain)
    .foregroundStyle(.secondary)
    .accessibilityLabel("Remove \(attachment.filename)")
  }
}
