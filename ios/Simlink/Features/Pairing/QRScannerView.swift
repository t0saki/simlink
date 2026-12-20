import SwiftUI
import Vision
import VisionKit

/// 扫二维码。用 VisionKit 的 DataScannerViewController，系统自带对焦、高亮和引导。
/// 模拟器和没有 A12 以上芯片的设备不支持，调用方据 `isSupported` 禁用入口；相机权限由调用方先申请。
struct QRScannerView: UIViewControllerRepresentable {
    /// 每识别到一个二维码调用一次（同一个码可能重复回调，调用方自己去重）。
    let onScan: (String) -> Void

    /// 设备支不支持扫码（模拟器、老机型不支持）。相机权限另外看：没授权时 `isAvailable` 为 false，但仍可以申请。
    static var isSupported: Bool {
        DataScannerViewController.isSupported
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isGuidanceEnabled: true,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        context.coordinator.onScan = onScan
        // 要等视图进了窗口才能开始；重复调用无害。
        if !scanner.isScanning { try? scanner.startScanning() }
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onScan: onScan)
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var onScan: (String) -> Void

        init(onScan: @escaping (String) -> Void) {
            self.onScan = onScan
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]
        ) {
            for item in addedItems {
                if case .barcode(let barcode) = item, let payload = barcode.payloadStringValue {
                    onScan(payload)
                }
            }
        }
    }
}
