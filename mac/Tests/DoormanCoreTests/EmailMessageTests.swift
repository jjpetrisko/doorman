import DoormanCore
import Foundation
import Testing

private func crlf(_ text: String) -> Data {
    Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8)
}

private func parse(_ text: String, maxTextLength: Int = 20_000) throws -> EmailMessage {
    try #require(EmailMessage.parse(rfc822: crlf(text), maxTextLength: maxTextLength))
}

private func emlx(_ text: String) -> Data {
    let message = crlf(text)
    return Data("\(message.count)\n".utf8) + message
}

private let pdfBytes: [UInt8] = {
    var rng = SplitMix64(state: 0x7064_66)
    return Array("%PDF-1.7\n".utf8) + (0..<300).map { _ in UInt8.random(in: 0...255, using: &rng) }
}()

private let attachmentsMessage = emlx(
    """
    Content-Type: multipart/mixed; boundary="outer"

    --outer
    Content-Type: multipart/alternative; boundary="alt"

    --alt
    Content-Type: text/plain

    See the files.
    --alt--
    --outer
    Content-Type: multipart/mixed; boundary="files"

    --files
    Content-Type: Application/PDF; name="ignored.pdf"
    Content-Disposition: attachment; filename*=UTF-8''r%C3%A9sum%C3%A9.pdf
    Content-Transfer-Encoding: base64

    \(Data(pdfBytes).base64EncodedString(options: .lineLength76Characters))
    --files
    Content-Disposition: attachment; filename="notes.txt"
    Content-Transfer-Encoding: quoted-printable

    Caf=C3=A9 au lait, =
    soft break
    x=3Dy
    --files--
    --outer--
    """)

private let nestedMessage = """
    From: Ada <ada@example.com>
    Subject: Nested
    Content-Type: multipart/mixed; boundary="outer"

    --outer
    Content-Type: multipart/related; boundary="rel"

    --rel
    Content-Type: multipart/alternative; boundary="alt"

    --alt
    Content-Type: text/plain; charset=us-ascii

    Deep plain text.
    --alt
    Content-Type: text/html

    <p>Deep html</p>
    --alt--
    --rel
    Content-Type: image/png; name="logo.png"
    Content-ID: <logo>
    Content-Transfer-Encoding: base64

    iVBORw0KGgo=
    --rel--
    --outer
    Content-Type: application/zip; name="archive.zip"
    Content-Disposition: attachment
    Content-Transfer-Encoding: base64

    UEsDBA==
    --outer
    Content-Type: message/rfc822

    Subject: Forwarded
    Content-Type: text/plain

    Forwarded text is only a fallback.
    --outer--

    """

struct EmailMessageTests {
    @Test func prefersQuotedPrintablePlainOverBase64HTML() throws {
        let message = try parse(
            """
            Subject: Plans
            Content-Type: multipart/alternative; boundary="alt"

            --alt
            Content-Type: text/plain; charset=utf-8
            Content-Transfer-Encoding: quoted-printable

            Let=E2=80=99s meet at the caf=C3=A9 at noon, then walk along the =
            river.
            --alt
            Content-Type: text/html; charset=utf-8
            Content-Transfer-Encoding: base64

            PHA+SFRNTCB2ZXJzaW9uPC9wPg==
            --alt--
            """)
        #expect(message.text == "Let’s meet at the café at noon, then walk along the river.")
        #expect(message.attachmentNames.isEmpty)
        #expect(!message.textWasTruncated)
    }

    @Test func decodesEncodedWordHeaders() throws {
        let message = try parse(
            """
            Subject: =?UTF-8?B?w4l0w6k=?=
             =?ISO-8859-1?Q?_=E0_Paris?=
            From: =?utf-8?q?Ren=C3?= =?utf-8?q?=A9e?= <renee@example.com>

            Hi
            """)
        #expect(message.headers["subject"] == "Été à Paris")
        #expect(message.headers["from"] == "Renée <renee@example.com>")
    }

    @Test func convertsHTMLToText() throws {
        let html = """
            <html><head><title>Ignored title</title><style>p { color: red; }</style></head>
            <body><!-- hidden comment --><script>alert("x")</script>
            <h1>Weekly&nbsp;update</h1><p>Fish &amp; chips <3 &#8212; &#x1F41F; &bogus;</p>
            <div>Line one<br>Line two</div>
            <p>   spaced    out   </p><p></p><p></p>
            <ul><li>First</li><li>Second</li></ul>
            </body></html>
            """
        let encoded = Data(html.utf8).base64EncodedString(options: .lineLength76Characters)
        let message = try parse(
            """
            Content-Type: text/html; charset=utf-8
            Content-Transfer-Encoding: base64

            \(encoded)
            """)
        #expect(
            message.text == """
                Weekly update

                Fish & chips <3 — 🐟 &bogus;

                Line one
                Line two

                spaced out

                First
                Second
                """)
    }

    @Test func listsAttachmentNames() throws {
        let message = try parse(
            """
            Content-Type: multipart/mixed; boundary=mix

            --mix
            Content-Type: text/plain

            See attached.
            --mix
            Content-Type: application/pdf
            Content-Disposition: attachment; filename*=UTF-8''r%C3%A9sum%C3%A9.pdf
            Content-Transfer-Encoding: base64

            JVBERi0=
            --mix
            Content-Type: text/plain; name="=?UTF-8?B?bm90ZXMg8J+TnS50eHQ=?="
            Content-Disposition: inline

            A named text part is an attachment, not the body.
            --mix
            Content-Type: image/png
            Content-Disposition: attachment;
             filename*0*=iso-8859-1'en'na%EFve;
             filename*1=" photo.png"

            --mix--
            """)
        #expect(message.attachmentNames == ["résumé.pdf", "notes 📝.txt", "naïve photo.png"])
        #expect(message.text == "See attached.")
    }

    @Test func findsTextInNestedMultiparts() throws {
        let message = try parse(nestedMessage)
        #expect(message.text == "Deep plain text.")
        #expect(message.attachmentNames == ["logo.png", "archive.zip"])
    }

    @Test func fallsBackToForwardedMessageText() throws {
        let message = try parse(
            """
            Content-Type: multipart/mixed; boundary="m"

            --m
            Content-Type: message/rfc822

            Subject: Inner
            Content-Type: text/html

            <p>Only the forwarded message has text.</p>
            --m--
            """)
        #expect(message.text == "Only the forwarded message has text.")
    }

    @Test func readsEmlxAndIgnoresPlistTrailer() throws {
        let rfc822 = crlf("Subject: Wrapped\nContent-Type: text/plain\n\nBody inside the wrapper.\n")
        let trailer = Data(
            """
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><dict><key>flags</key><integer>8590195713</integer></dict></plist>

            """.utf8)
        let emlx = Data("\(rfc822.count)        \n".utf8) + rfc822 + trailer
        let message = try #require(EmailMessage.parse(emlx: emlx))
        #expect(message.headers["subject"] == "Wrapped")
        #expect(message.text == "Body inside the wrapper.")
        #expect(EmailMessage.parse(emlx: rfc822) == nil)
    }

    @Test func readsPartialMessageWithOmittedAttachment() throws {
        let partial = """
            Content-Type: multipart/mixed; boundary="p"

            --p
            Content-Type: text/plain

            Body survives.
            --p
            Content-Type: application/pdf; name="big.pdf"
            Content-Disposition: attachment; filename="big.pdf"
            X-Apple-Content-Length: 123456

            """
        let message = try parse(partial)
        #expect(message.text == "Body survives.")
        #expect(message.attachmentNames == ["big.pdf"])
        #expect(EmailMessage.attachment(emlx: emlx(partial), index: 0) == nil)
    }

    @Test func handlesBareLineFeedsAndPaddedBoundaries() throws {
        let data = Data(
            """
            Content-Type: multipart/alternative; boundary=b

            --b  \t
            Content-Type: text/plain

            Unix line one
            Unix line two
            --b--\t

            """.utf8)
        let message = try #require(EmailMessage.parse(rfc822: data))
        #expect(message.text == "Unix line one\nUnix line two")
    }

    @Test func decodesLatin1AsWindows1252() throws {
        let body: [UInt8] = Array("Caf".utf8) + [0xE9, 0x20, 0x93] + Array("quoted".utf8) + [0x94]
        let data =
            crlf("Content-Type: text/plain; charset=ISO-8859-1\nContent-Transfer-Encoding: 8bit\n\n")
            + Data(body)
        let message = try #require(EmailMessage.parse(rfc822: data))
        #expect(message.text == "Café “quoted”")
    }

    @Test func truncatesLongText() throws {
        let message = try parse("Content-Type: text/plain\n\n0123456789abcdef", maxTextLength: 10)
        #expect(message.text == "0123456789")
        #expect(message.textWasTruncated)
        #expect(!message.allTextWasTruncated)
    }

    @Test func decodeBudgetMarksBothRepresentationsIncomplete() throws {
        let body = String(repeating: "x", count: (4 << 20) + 1)
        let message = try parse("Content-Type: text/plain\n\n" + body, maxTextLength: body.count)
        #expect(message.textWasTruncated)
        #expect(message.allTextWasTruncated)
    }

    @Test func survivesTruncationAtEveryOffset() throws {
        let data = crlf(nestedMessage)
        let plainComplete = try #require(data.firstRange(of: Data("Deep plain text.\r\n--alt\r\n".utf8)))
        let start = ContinuousClock.now
        for length in 0...data.count {
            let message = EmailMessage.parse(rfc822: data.prefix(length))
            if length >= plainComplete.upperBound {
                #expect(message?.text.hasPrefix("Deep plain text.") == true, "length \(length)")
            }
        }
        #expect(ContinuousClock.now - start < .seconds(10), "parsing must stay linear on hostile input")
    }

    @Test func survivesRandomMutations() {
        let data = crlf(nestedMessage)
        let interestingBytes = Array("\r\n-=?:;\"<>&#*'%_ \t".utf8) + [0x00, 0x80, 0xC3, 0xFF]
        var rng = SplitMix64(state: 0x6E69_6262_6C65)
        let start = ContinuousClock.now
        for _ in 0..<3_000 {
            var mutated = data
            for _ in 0..<Int.random(in: 1...4, using: &rng) {
                mutated[Int.random(in: 0..<mutated.count, using: &rng)] =
                    Bool.random(using: &rng)
                    ? interestingBytes.randomElement(using: &rng)!
                    : UInt8.random(in: 0...255, using: &rng)
            }
            _ = EmailMessage.parse(rfc822: mutated)
        }
        #expect(ContinuousClock.now - start < .seconds(10), "parsing must stay linear on hostile input")
    }

    @Test func extractsAttachmentsInListedOrder() throws {
        let names = try #require(EmailMessage.parse(emlx: attachmentsMessage)).attachmentNames
        #expect(names == ["résumé.pdf", "notes.txt"])

        let pdf = try #require(EmailMessage.attachment(emlx: attachmentsMessage, index: 0))
        #expect(pdf.name == names[0])
        #expect(pdf.mimeType == "application/pdf")
        #expect(pdf.data == Data(pdfBytes))

        let notes = try #require(EmailMessage.attachment(emlx: attachmentsMessage, index: 1))
        #expect(notes.name == names[1])
        #expect(notes.mimeType == "application/octet-stream")
        #expect(notes.data == Data("Café au lait, soft break\r\nx=y".utf8))
    }

    @Test func rejectsMissingAndOversizedAttachments() {
        #expect(EmailMessage.attachment(emlx: attachmentsMessage, index: 2) == nil)
        #expect(EmailMessage.attachment(emlx: attachmentsMessage, index: -1) == nil)
        #expect(EmailMessage.attachment(emlx: attachmentsMessage, index: 0, maxBytes: pdfBytes.count) != nil)
        #expect(
            EmailMessage.attachment(emlx: attachmentsMessage, index: 0, maxBytes: pdfBytes.count - 1) == nil)
    }

    @Test func refusesAttachmentCutByDecodeBudget() throws {
        func forwarding(_ size: Int) -> Data {
            let inner =
                "Content-Type: application/octet-stream; name=\"big.bin\"\r\n\r\n"
                + String(repeating: "a", count: size)
            let encoded = Data(inner.utf8).base64EncodedString(options: .lineLength76Characters)
            return emlx(
                """
                Content-Type: multipart/mixed; boundary=m

                --m
                Content-Type: message/rfc822
                Content-Transfer-Encoding: base64

                \(encoded)
                --m--
                """)
        }
        let small = try #require(EmailMessage.attachment(emlx: forwarding(1_000), index: 0))
        #expect(small.data.count == 1_000)

        let large = forwarding(5 << 20)
        #expect(EmailMessage.parse(emlx: large)?.attachmentNames == ["big.bin"])
        #expect(EmailMessage.attachment(emlx: large, index: 0) == nil)
    }

    @Test func boundsHostileStructure() throws {
        let levels = 0..<2_000
        let deep =
            levels.map { "Content-Type: multipart/mixed; boundary=b\($0)\n\n--b\($0)\n" }.joined()
            + "Content-Type: text/plain\n\ntoo deep"
            + levels.reversed().map { "\n--b\($0)--" }.joined()

        let manyParts =
            "Content-Type: multipart/mixed; boundary=m\n\n"
            + (0..<1_000).map { "--m\nContent-Type: text/plain\n\npart \($0)\n" }.joined() + "--m--\n"

        let unclosedStyles =
            "Content-Type: text/html\n\n"
            + String(repeating: "<style>", count: 100_000) + "visible"

        let start = ContinuousClock.now
        #expect(try parse(deep).text == "")
        #expect(try parse(manyParts).text.components(separatedBy: "\n\n").count <= 200)
        #expect(try parse(unclosedStyles).text == "visible")
        #expect(ContinuousClock.now - start < .seconds(10), "parsing must stay linear on hostile input")
    }
}

@Test func reportsPartsPastTheLimitAsUnread() throws {
    let parts = (0..<205).map { "--b\r\nContent-Type: text/plain\r\n\r\nPart \($0)\r\n" }.joined()
    let raw = "Content-Type: multipart/mixed; boundary=\"b\"\r\n\r\n\(parts)--b--\r\n"
    let email = try #require(EmailMessage.parse(rfc822: Data(raw.utf8)))
    #expect(!email.readEveryPart)
}

@Test func noticesAPartThatWouldTravelUnnamed() throws {
    let inline = try #require(
        EmailMessage.parse(
            rfc822: crlf(
                """
                Content-Type: multipart/related; boundary="b"

                --b
                Content-Type: text/html

                <img src="cid:logo">
                --b
                Content-Type: image/png
                Content-ID: <logo>

                iVBORw0KGgo=
                --b--
                """)))
    #expect(inline.hasUnnamedParts)
    #expect(try #require(EmailMessage.parse(emlx: attachmentsMessage)).hasUnnamedParts == false)
}

@Test func incompleteStructureCannotAuthorizeForwarding() throws {
    let prefix = "Content-Type: multipart/mixed; boundary=b\n\n--b\nContent-Type: text/plain\n\nPreview\n--b\n"
    let file = "Content-Type: application/pdf; name=menu.pdf\n"
    for tail in [file + "\nABC", file + "X-Apple-Content-Length: 100\n\nABC\n--b--",
        "Content-Type: multipart/mixed; boundary=absent\n\nmissing\n--b--"] {
        let result = try parse(prefix + tail)
        #expect(result.text == "Preview")
        #expect(!result.readEveryPart)
        #expect(EmailMessage.attachment(emlx: emlx(prefix + tail), index: 0) == nil)
    }
}
