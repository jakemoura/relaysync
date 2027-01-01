import Flutter
import UIKit

final class SignalTabFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(_ messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64,
              arguments args: Any?) -> FlutterPlatformView {
    SignalTabBar(frame: frame, id: viewId, messenger: messenger, configuration: args)
  }
}

private final class SignalTabBar: NSObject, FlutterPlatformView, UITabBarDelegate {
  private let container: UIView
  private let bar = UITabBar()
  private let channel: FlutterMethodChannel
  private let symbols = ["waveform.path.ecg", "clock.arrow.circlepath", "alarm", "gearshape"]

  init(frame: CGRect, id: Int64, messenger: FlutterBinaryMessenger, configuration: Any?) {
    container = UIView(frame: frame)
    channel = FlutterMethodChannel(name: "relaysync/tabs/\(id)", binaryMessenger: messenger)
    super.init()
    // Leave room above the bar for the raised selection lens during a drag.
    container.addSubview(bar)
    bar.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      bar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      bar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      bar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
      bar.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
    ])
    bar.delegate = self
    _ = configure(configuration)
    channel.setMethodCallHandler { [weak self] call, reply in
      guard call.method == "update" else { return reply(FlutterMethodNotImplemented) }
      guard self?.configure(call.arguments) == true else {
        return reply(FlutterError(code: "invalid_tabs", message: "Invalid tab configuration", details: nil))
      }
      reply(nil)
    }
  }

  deinit {
    channel.setMethodCallHandler(nil)
  }

  func view() -> UIView { container }

  private func configure(_ value: Any?) -> Bool {
    guard let config = value as? [String: Any],
          let labels = config["labels"] as? [String], labels.count == symbols.count,
          let selected = config["selected"] as? Int, labels.indices.contains(selected),
          let dark = config["dark"] as? Bool, let tint = config["tint"] as? NSNumber else {
      return false
    }
    // UIKit supplies the glass, interactive lens and accessibility adaptations.
    bar.overrideUserInterfaceStyle = dark ? .dark : .light
    let rgb = tint.uint32Value
    bar.tintColor = UIColor(red: CGFloat((rgb >> 16) & 255) / 255,
                            green: CGFloat((rgb >> 8) & 255) / 255,
                            blue: CGFloat(rgb & 255) / 255, alpha: 1)
    if bar.items?.compactMap(\.title) != labels {
      bar.items = labels.enumerated().map { index, label in
        UITabBarItem(title: label, image: UIImage(systemName: symbols[index]), tag: index)
      }
    }
    if bar.selectedItem?.tag != selected {
      bar.selectedItem = bar.items?[selected]
    }
    return true
  }

  func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
    channel.invokeMethod("select", arguments: item.tag)
  }
}
