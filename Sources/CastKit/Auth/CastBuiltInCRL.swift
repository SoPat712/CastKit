// Copyright 2023 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the THIRD-PARTY-NOTICES.md file.
//
// The list and its date are Chromium's, unchanged, from
// components/media_router/common/providers/cast/certificate/cast_fallback_crl.h.

import Foundation

/// The revocation list that comes with Chromium, signed by Google like the lists that devices send.
///
/// Chromium accepts a device that sends no list of its own if this one doesn't revoke it, and as an old list says
/// little about new devices, it stops using it 20 weeks after the browser was built. CastKit only ever refuses devices
/// by it and still requires a current list from the device or the cache. What was revoked once stays revoked, so here
/// the list has no last day.
enum CastBuiltInCRL {
    /// The list's own dates, and those of the certificate that signed it, passed in 2023. Chromium checks that
    /// certificate as of this moment, at which it was valid.
    static let signerCheckDate = Date(timeIntervalSince1970: 1_692_255_600)

    /// The list with its signature verified, once per process and away from the main thread.
    static let verified: Result<CastCRL, any Error> = Result {
        try CastCRL.verify(
            bundle, root: CastCertificate(CastTrustRoots.crl), now: signerCheckDate, checksOwnDates: false
        )
    }

    static let bundle = Data(base64Encoded: """
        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
        SzbNxhQ6VfypmAFDbFFC
        """, options: .ignoreUnknownCharacters)!
}
