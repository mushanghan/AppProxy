import SwiftUI

struct ProxyOverview: View {
  let active: Bool
  let busy: Bool
  let status: String
  let selected: String
  let nodes: [String]
  let delay: Int?
  let toggle: () -> Void
  let select: (String) -> Void

  var body: some View {
    VStack(spacing: 36) {
      VStack(spacing: 10) {
        Text("ChatGPT").font(.title2.weight(.semibold))
        ProxyStatus(text: status, active: active)
      }
      ProxyPowerButton(active: active, busy: busy, action: toggle)
      ProxyNodePicker(selected: selected, nodes: nodes, delay: delay, select: select)
    }
    .frame(maxWidth: 320)
    .padding(.horizontal, 36).padding(.vertical, 36)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

struct ProxyPowerButton: View {
  let active: Bool
  let busy: Bool
  var compact = false
  let action: () -> Void

  var body: some View {
    VStack(spacing: compact ? 12 : 18) {
      Button(action: action) {
        ZStack {
          Circle().fill(Color.accentColor)
          if busy {
            ProgressView().controlSize(.regular).tint(.white)
          } else {
            Image(systemName: "power")
              .font(.system(size: compact ? 28 : 42, weight: .medium))
              .foregroundStyle(.white)
          }
        }.frame(width: compact ? 80 : 128, height: compact ? 80 : 128)
          .contentShape(Circle())
      }
      .buttonStyle(PowerButtonStyle())
      .disabled(busy)
      .accessibilityLabel(active ? "关闭代理" : "开启代理")
      .help(active ? "先退出 ChatGPT，再关闭代理" : "退出 ChatGPT 后，点击开启并重新打开")
      Text(active ? "关闭代理" : "开启代理")
        .font(compact ? .headline : .title3.weight(.semibold))
    }
  }
}

private struct PowerButtonStyle: ButtonStyle {
  @Environment(\.isEnabled) private var enabled
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.opacity(!enabled ? 0.45 : configuration.isPressed ? 0.75 : 1)
  }
}

struct ProxyNodePicker: View {
  let selected: String
  let nodes: [String]
  let delay: Int?
  let select: (String) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("当前节点").font(.caption).foregroundStyle(.secondary)
      HStack(spacing: 10) {
        Image(systemName: "network").foregroundStyle(.secondary)
        if nodes.isEmpty {
          Text(selected).foregroundStyle(.secondary).lineLimit(1)
        } else {
          Menu {
            ForEach(nodes, id: \.self) { node in
              Button {
                select(node)
              } label: {
                if node == selected { Label(node, systemImage: "checkmark") } else { Text(node) }
              }
            }
          } label: {
            Text(selected).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
          }
          .menuStyle(.borderlessButton)
          .accessibilityLabel("选择代理节点")
        }
        if let delay {
          Text("\(delay) ms").font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        if nodes.isEmpty { Spacer(minLength: 0) }
      }
      .padding(.horizontal, 14).padding(.vertical, 14)
      .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
    }
  }
}

struct ProxyStatus: View {
  let text: String
  let active: Bool
  var body: some View {
    HStack(spacing: 6) {
      Circle().fill(active ? Color.green : Color.secondary.opacity(0.55))
        .frame(width: 6, height: 6).accessibilityHidden(true)
      Text(text).font(.callout).foregroundStyle(.secondary)
    }
  }
}
