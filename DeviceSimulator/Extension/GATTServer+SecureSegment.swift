//
//  GATTServer+SecureSegment.swift
//  LoopDeviceSimulator
//
//  Created by Nathaniel Hamming on 2026-12-11.
//  Copyright © 2026 Tidepool Project. All rights reserved.
//

import CoreBluetooth
import BluetoothCommonKit

extension GATTServer {
    /// ACS payload per segment when nothing better is known: with the 1-octet segmentation header it fits the
    /// 23-octet ATT MTU every central supports.
    static let defaultSecureSegmentSize = 19

    /// Payload octets per ACS segment that every subscribed central can take in one notification: the smallest
    /// `maximumUpdateValueLength` (ATT MTU less the 3-octet ATT header) less the segmentation header. The default
    /// while nobody is subscribed. Core Bluetooth truncates a notification longer than the central can take, so
    /// the server never sends past this.
    var negotiatedSecureSegmentSize: Int {
        guard let smallest = subscribedCentrals.map(\.maximumUpdateValueLength).min() else { return Self.defaultSecureSegmentSize }
        return max(Self.defaultSecureSegmentSize, smallest - 1)
    }

    /// "182 octets (ATT MTU 185)", or the default marked as such.
    static func describeSecureSegment(_ size: Int) -> String {
        size == defaultSecureSegmentSize ? "\(size) octets (ACS default)" : "\(size) octets (ATT MTU \(size + 4))"
    }
}
