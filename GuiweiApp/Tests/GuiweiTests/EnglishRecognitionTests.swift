import XCTest
@testable import Guiwei
import FilewiseCore

// 英文文档内容识别。命门不是「多认出几种英文票据」，而是「补英文的同时一个中文判定都不许变」，
// 以及「宁可抽不到，也绝不把版本号/编号/价格当成日期」——项目里出过一次共享正则被改宽、
// 「版本 1.10.9」被吃成日期、全文回扫放大成确定性错排期的事故。
// 所以本文件三块并重：正向（六类英文票据）、负空间（期望值＝抽不到）、中文零回归。
final class EnglishRecognitionTests: XCTestCase {

    // 界面语言会影响两件事：纯数字日期的 M/D 倾向、票面无币种标记时的兜底币种。
    // 测试里显式切换并还原，避免依赖跑测机器的系统语言。
    private func withLanguage(_ code: String?, _ body: () -> Void) {
        let previous = Loc.shared.override
        Loc.shared.setOverride(code)
        defer { Loc.shared.setOverride(previous) }
        body()
    }

    private func fakeURL(_ name: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name)
    }

    // MARK: - 1. 日期：英文写法

    func testMonthNameDates() {
        let cases: [(String, String)] = [
            ("Invoice Date: June 18, 2026", "2026-06-18"),
            ("Invoice Date: Jun 18, 2026", "2026-06-18"),
            ("Dated 18 June 2026", "2026-06-18"),
            ("Dated 18 Jun 2026", "2026-06-18"),
            ("Issued on Sept 5, 2026", "2026-09-05"),
            ("Issued on September 5, 2026", "2026-09-05"),
            ("issued on sep 5 2026", "2026-09-05"),
            ("SIGNED MARCH 12, 2026", "2026-03-12"),
            ("Effective 1st March 2026", "2026-03-01"),
            ("Due: Dec 31, 26", "2026-12-31"),
            ("Filed on 3 May 2026", "2026-05-03"),
            ("Feb 29, 2024 leap day", "2024-02-29"),
        ]
        for (text, expected) in cases {
            let hit = ScenarioDetector.contentDateHit(text, monthFirst: true)
            XCTAssertEqual(hit.iso, expected, "月份名日期没抽对：\(text)")
            XCTAssertFalse(hit.guessed, "月份名是唯一解，不该标成猜的：\(text)")
        }
    }

    func testNumericDatesWithUniqueReading() {
        // 有一个数 >12 → 唯一解，两种语言倾向下结果必须一致
        let cases: [(String, String)] = [
            ("Date: 06/18/2026", "2026-06-18"),
            ("Date: 6/18/26", "2026-06-18"),
            ("Date: 18-06-2026", "2026-06-18"),
            ("Date: 06.18.2026", "2026-06-18"),
            ("Date: 31/12/2026", "2026-12-31"),
        ]
        for (text, expected) in cases {
            for monthFirst in [true, false] {
                let hit = ScenarioDetector.contentDateHit(text, monthFirst: monthFirst)
                XCTAssertEqual(hit.iso, expected, "唯一解日期没抽对（monthFirst=\(monthFirst)）：\(text)")
                XCTAssertFalse(hit.guessed, "唯一解不该标成猜的：\(text)")
            }
        }
    }

    func testAmbiguousNumericDateFollowsLanguageAndIsMarkedGuessed() {
        let text = "Invoice Date: 03/04/2026"
        let us = ScenarioDetector.contentDateHit(text, monthFirst: true)
        XCTAssertEqual(us.iso, "2026-03-04", "en 下 03/04/2026 = 3 月 4 日")
        XCTAssertTrue(us.guessed, "两数都 ≤12 时必须标成猜的，调用方才知道别拿它加分")

        let eu = ScenarioDetector.contentDateHit(text, monthFirst: false)
        XCTAssertEqual(eu.iso, "2026-04-03", "非 en 下 03/04/2026 = 4 月 3 日")
        XCTAssertTrue(eu.guessed)
    }

    func testAmbiguityTendencyComesFromInterfaceLanguage() {
        withLanguage("en") {
            XCTAssertTrue(ScenarioDetector.prefersMonthFirst)
            XCTAssertEqual(ScenarioDetector.contentDateHit("Date: 03/04/2026").iso, "2026-03-04")
        }
        withLanguage("zh-Hans") {
            XCTAssertFalse(ScenarioDetector.prefersMonthFirst)
            XCTAssertEqual(ScenarioDetector.contentDateHit("Date: 03/04/2026").iso, "2026-04-03")
        }
    }

    func testTwoDigitYearAndOutOfRangeYears() {
        XCTAssertEqual(ScenarioDetector.contentDateHit("Date: 6/18/26", monthFirst: true).iso, "2026-06-18")
        // 2095 超出「2000..今年+1」的合理区间 → 不认（版本号 1.10.95 这类噪声就是靠它挡住的）
        XCTAssertEqual(ScenarioDetector.contentDateHit("build 1.10.95", monthFirst: true).iso, "")
        XCTAssertEqual(ScenarioDetector.contentDateHit("Date: 06/18/1998", monthFirst: true).iso, "")
    }

    func testInvalidCalendarDatesRejected() {
        // 往返校验必须照样生效：2 月 30 日、13 月、32 日一律不认
        XCTAssertEqual(ScenarioDetector.contentDateHit("February 30, 2026", monthFirst: true).iso, "")
        XCTAssertEqual(ScenarioDetector.contentDateHit("Feb 31, 2026", monthFirst: true).iso, "")
        XCTAssertEqual(ScenarioDetector.contentDateHit("开票日期：2026-02-30", monthFirst: false).iso, "")
        XCTAssertEqual(ScenarioDetector.contentDateHit("captured at 14.32.01", monthFirst: true).iso, "")
    }

    func testNearKeywordStillWinsOverFirstDateInText() {
        let t = """
        Order placed 1 May 2026
        Invoice Date: June 18, 2026
        """
        XCTAssertEqual(ScenarioDetector.contentDate(t, near: ["Invoice Date"]), "2026-06-18")
        XCTAssertEqual(ScenarioDetector.contentDate(t), "2026-05-01", "没给关键词时仍是文中第一个合理日期")
    }

    // MARK: - 2. 负空间探针：期望值 = 抽不到

    func testNegativeSpaceProbesYieldNoDate() {
        let probes = [
            "Filewise version 1.10.9 released today",
            "版本 1.10.9 已发布",
            "semver 10.4.26",               // 点分 + 两位年 = 版本号的形状，不是 2026-10-04
            "app build 2.5.26",
            "section 1.2.3.4",
            "IP 192.168.1.1",
            "Upgrade to V2.0 now",
            "Price: $3.99 per month",
            "价格 ¥3.99",
            "Meeting in Room 3",
            "会议室 3 号",
            "Invoice INV-12345 attached",
            "客服热线 12306",
            "Order 20260618001 shipped",
            "订单号 20260618001",
            "Page 3 of 10",
            "Reference ch_3PkQ2xA1",
            "Total 1,280.00 USD",
            "May 2026 report",              // 只有年月没有日 → 不是日期
            "Sales up 12.5% in Q3",
            "Call 010-8888-6666",
            "Account ****4417",
            "SKU 12/24/A",                  // 第三段不是年份
        ]
        for probe in probes {
            for monthFirst in [true, false] {
                let hit = ScenarioDetector.contentDateHit(probe, monthFirst: monthFirst)
                XCTAssertEqual(hit.iso, "", "负空间探针被误读成日期（monthFirst=\(monthFirst)）：\(probe) → \(hit.iso)")
            }
        }
    }

    func testNegativeSpaceProbesYieldNoMonth() {
        for probe in ["Filewise version 1.10.9", "Order 20260618001", "Meeting in Room 3", "2025-3 million raised"] {
            XCTAssertEqual(ScenarioDetector.contentMonth(probe), "", "负空间探针被误读成月份：\(probe)")
        }
    }

    // MARK: - 3. 金额与币种

    func testTotalDueBeatsSubtotal() {
        let t = """
        Subtotal                 $100.00
        Sales Tax                  $8.00
        Total Due                $108.00
        """
        XCTAssertEqual(ScenarioDetector.amount(t), "$108", "要总额不要小计")
    }

    func testEnglishTotalAnchors() {
        XCTAssertEqual(ScenarioDetector.amount("Amount Due: €1,280.00"), "€1280")
        XCTAssertEqual(ScenarioDetector.amount("Balance Due £45.50"), "£45.50")
        XCTAssertEqual(ScenarioDetector.amount("Grand Total    $65.40"), "$65.40")
        XCTAssertEqual(ScenarioDetector.amount("Order Total: USD 240.00"), "$240")
        XCTAssertEqual(ScenarioDetector.amount("Amount Paid 89.00 EUR"), "€89")
    }

    func testEuropeanDecimalCommaReturnsEmptyRatherThanWrongAmount() {
        // 1.280,00 = 一千二百八十，被读成 1.280 就差 1000 倍。不支持就返回空，绝不给错数。
        XCTAssertEqual(ScenarioDetector.amount("Total Due 1.280,00 EUR"), "")
        XCTAssertEqual(ScenarioDetector.amount("Gesamtbetrag €1.280,00"), "")
    }

    func testChineseAmountsUnchanged() {
        XCTAssertEqual(ScenarioDetector.amount("金额 ¥3500.00"), "¥3500")
        XCTAssertEqual(ScenarioDetector.amount("价税合计 ¥1,280.00"), "¥1280", "美式千分位不能被欧式护栏误伤")
        XCTAssertEqual(ScenarioDetector.amount("合计 1280.00 元"), "¥1280")
        XCTAssertEqual(ScenarioDetector.amount("实付 ¥88"), "¥88")
    }

    func testCurrencyFallbackFollowsLanguageOnlyWhenUnmarked() {
        XCTAssertEqual(ScenarioDetector.inferCurrency("价税合计 1280.00 元"), "¥")
        XCTAssertEqual(ScenarioDetector.inferCurrency("Total $12"), "$")
        XCTAssertEqual(ScenarioDetector.inferCurrency("Total €12"), "€")
        XCTAssertEqual(ScenarioDetector.inferCurrency("Total £12"), "£")
        // 票面一个币种标记都没有时才看界面语言
        withLanguage("en") { XCTAssertEqual(ScenarioDetector.inferCurrency("Total Due 42.00"), "$") }
        withLanguage("zh-Hans") { XCTAssertEqual(ScenarioDetector.inferCurrency("Total Due 42.00"), "¥") }
        // 有人民币标记时永远是 ¥（与改动前一致，$ 与 ¥ 同现也不翻案）
        withLanguage("en") { XCTAssertEqual(ScenarioDetector.inferCurrency("合计 ¥100 / $14"), "¥") }
        // 票面是中文的（支付宝截图常常只写数字）→ 文件语言压过界面语言，英文界面也不该把它变成 $
        withLanguage("en") {
            XCTAssertEqual(ScenarioDetector.inferCurrency("支付宝\n交易成功\n金额 128.00"), "¥")
            XCTAssertEqual(ScenarioDetector.amount("支付宝\n交易成功\n金额 128.00"), "¥128")
        }
    }

    func testInvoiceTotalKeepsChineseRulesAndFallsBackOnlyForEnglishTickets() {
        let cn = "上海宜家家居有限公司\n电子发票\n价税合计（小写）¥1280.00\n税额 ¥70.59"
        XCTAssertEqual(ScenarioDetector.invoiceTotal(cn), "¥1280", "中文票仍只认（小写）/票价/价税合计")
        // 中文票缺锚点时宁可留空，绝不退回「取最大数」那套（历史上抓错 30/86）
        XCTAssertEqual(ScenarioDetector.invoiceTotal("电子发票\n合计 ¥999.00"), "")
        // 整票不含汉字 → 英文票，才走通用 amount()
        XCTAssertEqual(ScenarioDetector.invoiceTotal("INVOICE\nSubtotal $100.00\nTotal Due $108.00"), "$108")
    }

    // MARK: - 4. 英文票面的交易方

    func testEnglishPartiesFromLayoutAnchors() {
        let t = """
        INVOICE
        Sold By: Northwind Traders, Inc.
        Bill To: Acme Corporation
        Total Due $1,280.00
        """
        let p = ScenarioDetector.invoiceParties(t)
        XCTAssertEqual(p.seller, "Northwind Traders, Inc.")
        XCTAssertEqual(p.buyer, "Acme Corporation")
    }

    func testEnglishPartiesFromLegalSuffixWhenNoSellerAnchor() {
        let t = """
        Ridgeline Studio LLC
        1200 Pike Street

        Bill To:
        Blue Bottle Coffee Co.
        """
        let p = ScenarioDetector.invoiceParties(t)
        XCTAssertEqual(p.seller, "Ridgeline Studio LLC", "没有 Sold By 锚点时退回法人后缀，且不能跟买方重名")
        XCTAssertEqual(p.buyer, "Blue Bottle Coffee Co.")
    }

    func testPartyNoiseFiltering() {
        XCTAssertEqual(ScenarioDetector.cleanOrgName("123 Main Street, Seattle"), "", "地址行不是公司名")
        XCTAssertEqual(ScenarioDetector.cleanOrgName("billing@northwind.example"), "", "邮箱不是公司名")
        XCTAssertEqual(ScenarioDetector.cleanOrgName("Invoice"), "", "票面标签不是公司名")
        XCTAssertEqual(ScenarioDetector.cleanOrgName("A"), "", "太短")
        XCTAssertEqual(ScenarioDetector.cleanOrgName("Acme Corp, 500 Market Street"), "Acme Corp", "逗号后是门牌号就切掉")
        XCTAssertEqual(ScenarioDetector.cleanOrgName("  Northwind Traders, Inc.  "), "Northwind Traders, Inc.")
        // 锚点后面跟的是地址行时，宁可给空，不给一个假名字
        XCTAssertEqual(ScenarioDetector.enParties("Bill To:\n500 Market Street\n").buyer, "")
    }

    func testChineseInvoicePartiesUnchanged() {
        let t = "购买方 名称：杭州某某科技有限公司 统一社会信用代码 91330000X\n销售方 名称：上海宜家家居有限公司 统一社会信用代码 91310000Y"
        let p = ScenarioDetector.invoiceParties(t)
        XCTAssertEqual(p.buyer, "杭州某某科技有限公司")
        XCTAssertEqual(p.seller, "上海宜家家居有限公司")

        // 只抽到一方时也照旧：中文侧有命中就绝不进英文分支
        let one = ScenarioDetector.invoiceParties("上海宜家家居有限公司\n电子发票\n价税合计（小写）¥1280.00")
        XCTAssertEqual(one.buyer, "")
        XCTAssertEqual(one.seller, "上海宜家家居有限公司")
    }

    // MARK: - 4.5 英文机构名（银行 / 航司 / 酒店）

    func testEnglishBankInstitutionNames() {
        let cases: [(String, String)] = [
            ("JPMORGAN CHASE BANK, N.A.\nP O Box 182051\nColumbus, OH 43218", "JPMORGAN CHASE BANK, N.A."),
            ("Wells Fargo Bank, N.A.\nStatement Period: June 2026", "Wells Fargo Bank, N.A."),
            ("Bank of America, N.A.\nAccount Summary", "Bank of America, N.A."),
            ("FIRST HORIZON BANK\nBilling Statement", "FIRST HORIZON BANK"),
            ("Navy Federal Credit Union\nAccount Summary", "Navy Federal Credit Union"),
            ("Monthly statement issued by Ridgeline Savings Bank for your account", "Ridgeline Savings Bank"),
        ]
        for (text, expected) in cases {
            XCTAssertEqual(ScenarioDetector.enInstitution(text, tail: ScenarioDetector.enBankTailRx), expected, "机构名没抽对：\(text.prefix(30))")
        }
    }

    func testEnglishTravelInstitutionNames() {
        let cases: [(String, String)] = [
            ("UNITED AIRLINES\nElectronic Ticket Itinerary", "UNITED AIRLINES"),
            ("Delta Air Lines\nBoarding Pass", "Delta Air Lines"),
            ("Hilton Garden Inn Seattle\nBooking Confirmation", "Hilton Garden Inn Seattle"),
            ("British Airways\nFlight BA286", "British Airways"),
            ("Your reservation at Cascade Mountain Resort is confirmed", "Cascade Mountain Resort"),
        ]
        for (text, expected) in cases {
            XCTAssertEqual(ScenarioDetector.enInstitution(text, tail: ScenarioDetector.enTravelTailRx), expected, "机构名没抽对：\(text.prefix(30))")
        }
    }

    // 负空间：宁可回落 Bank_Statement，也不要塞一个错机构名
    func testInstitutionNegativeSpace() {
        let bankProbes = [
            "Financial Summary\nAccount Summary",              // 标题不是机构名（词尾前必须有词）
            "Beginning Balance 4,210.55",                      // Beginning 里没有 \bInn\b，Balance 也不是行名
            "The Bank will notify you of any changes",         // 行文
            "Your bank may charge a fee",
            "1200 Bank Street, Seattle WA",                    // 地址行
            "Statement Period: June 1 - June 30",
        ]
        for p in bankProbes {
            XCTAssertEqual(ScenarioDetector.enInstitution(p, tail: ScenarioDetector.enBankTailRx), "", "不该被当成银行名：\(p)")
        }
        let travelProbes = [
            "Inner Circle members meeting notes",              // Inner ≠ Inn（\b 的命门）
            "Beginning of the trip checklist",
            "1200 Airway Road, Seattle WA",                    // 地址行
            "All Suites are non-smoking",                      // 行文
            "Hotel policy: check-out before 11 AM",            // 词尾前没有名字
        ]
        for p in travelProbes {
            XCTAssertEqual(ScenarioDetector.enInstitution(p, tail: ScenarioDetector.enTravelTailRx), "", "不该被当成航司/酒店名：\(p)")
        }
    }

    // MARK: - 5. 无意义文件名

    func testGenericNamesRecognized() {
        let generic = [
            "Untitled.txt", "Untitled document.pages", "Document1.docx", "Document 2.docx",
            "Scan.pdf", "Scanned Document.pdf", "IMG_1234.jpg", "DSC_0001.JPG", "DSCN0042.jpg",
            "PXL_20260618.jpg", "download (3).pdf", "file.pdf", "files.zip", "New Text Document.txt",
            "Copy of quarterly notes.pdf", "image.png", "photo.heic", "temp.txt", "20260618.pdf",
            "新建文本文档.txt", "未命名.txt", "扫描件_001.pdf", "微信图片20260618.jpg", "下载 (2).pdf",
        ]
        for name in generic {
            XCTAssertTrue(ScenarioDetector.isGenericName(name), "应判为无意义文件名：\(name)")
        }
    }

    func testMeaningfulNamesNotFlaggedAsGeneric() {
        let meaningful = [
            "Northwind invoice June.pdf", "2026 Q2 board deck.key", "Acme MSA signed.pdf",
            "Invoice 12345.pdf", "Report 2026.docx", "Contract V2.pdf", "photo of alice.jpg",
            "上海宜家家居有限公司_发票_¥1280.pdf", "行程单_北京-上海.pdf", "会议纪要 0618.md",
        ]
        for name in meaningful {
            XCTAssertFalse(ScenarioDetector.isGenericName(name), "不该判为无意义文件名：\(name)")
        }
    }

    // MARK: - 6. 端到端：六类英文文档

    func testEnglishInvoices() async {
        let usInvoice = """
        Northwind Traders, Inc.
        1200 Pike Street, Seattle, WA 98101

        INVOICE

        Invoice Number: INV-2026-0417
        Invoice Date: June 18, 2026
        Due Date: July 18, 2026

        Bill To:
        Acme Corporation
        500 Market Street, San Francisco, CA 94105

        Description                  Qty     Amount
        Annual subscription           1    $1,200.00
        Onboarding service            1       $80.00

        Subtotal                            $1,280.00
        Tax (0%)                                $0.00
        Total Due                           $1,280.00

        Payment terms: Net 30
        """
        var m = await ScenarioDetector.detect(url: fakeURL("download (3).pdf"), text: usInvoice, src: "pdf-text", model: "")
        XCTAssertEqual(m.kind, .invoice)
        XCTAssertEqual(m.datePrefix, "2026-06-18")
        XCTAssertTrue(m.base.contains("Northwind"), "开票方要进文件名：\(m.base)")
        XCTAssertTrue(m.base.contains("Acme"), "报销单位要进文件名：\(m.base)")
        XCTAssertTrue(m.base.contains("1280"), "金额要进文件名：\(m.base)")
        XCTAssertTrue(m.renameReady)

        let receipt = """
        BLUE BOTTLE COFFEE
        Sales Receipt

        Receipt Number: 4417-0092
        Date: 03/18/2026

        Sold By: Blue Bottle Coffee Co.
        Bill To: Reilly Graham

        1 x Espresso Blend 12oz          $22.00
        1 x Pour Over Kit                $38.00

        Subtotal                         $60.00
        Sales Tax                         $5.40
        Grand Total                      $65.40
        """
        m = await ScenarioDetector.detect(url: fakeURL("Scan.pdf"), text: receipt, src: "pdf-text", model: "")
        XCTAssertEqual(m.kind, .invoice)
        XCTAssertEqual(m.datePrefix, "2026-03-18")
        XCTAssertTrue(m.base.contains("Blue_Bottle"), "卖方要进文件名：\(m.base)")
        XCTAssertTrue(m.base.contains("65.40"), "要总额不要小计：\(m.base)")
    }

    func testEnglishPayments() async {
        let paypal = """
        PayPal
        You sent a payment

        Payment Confirmation
        Transaction ID: 8XK99201LM
        Paid on: March 4, 2026
        Amount: $240.00
        To: Figma Inc.
        Status: Payment Received
        """
        var m = await ScenarioDetector.detect(url: fakeURL("IMG_2201.png"), text: paypal, src: "image-ocr", model: "")
        XCTAssertEqual(m.kind, .payment)
        XCTAssertEqual(m.datePrefix, "2026-03-04")
        XCTAssertTrue(m.base.contains("PayPal"), "渠道要进文件名：\(m.base)")
        XCTAssertTrue(m.base.contains("$240"), "金额要进文件名：\(m.base)")

        let charge = """
        Transaction Complete

        Your card was charged.
        Merchant: Ridgeline Studio
        Amount charged: $89.00
        Date: 18 June 2026
        Reference: ch_3PkQ2xA1
        """
        m = await ScenarioDetector.detect(url: fakeURL("Untitled.png"), text: charge, src: "image-ocr", model: "")
        XCTAssertEqual(m.kind, .payment)
        XCTAssertEqual(m.datePrefix, "2026-06-18")
        XCTAssertTrue(m.base.contains("$89"), "金额要进文件名：\(m.base)")
        XCTAssertFalse(m.base.isEmpty)
    }

    func testEnglishBankStatements() async {
        let checking = """
        FIRST HORIZON BANK
        Billing Statement

        Account Number: ****4417
        Statement Period: June 1, 2026 - June 30, 2026

        Opening Balance          $4,210.55
        Deposits                 $2,000.00
        Withdrawals              $1,120.30
        Closing Balance          $5,090.25
        """
        var m = await ScenarioDetector.detect(url: fakeURL("download.pdf"), text: checking, src: "pdf-text", model: "")
        XCTAssertEqual(m.kind, .bankStatement)
        XCTAssertEqual(m.datePrefix, "2026-06")
        XCTAssertTrue(m.base.contains("FIRST_HORIZON_BANK"), "机构名要进文件名，不能只剩一个通用『对账单』：\(m.base)")

        let card = """
        JPMORGAN CHASE BANK, N.A.
        P O Box 182051
        Columbus, OH 43218

        Account Summary
        Statement Date: 07/15/2026
        Previous Balance: $1,204.11
        New Balance: $842.36
        Minimum Payment Due: $25.00
        """
        m = await ScenarioDetector.detect(url: fakeURL("Document1.pdf"), text: card, src: "pdf-text", model: "")
        XCTAssertEqual(m.kind, .bankStatement)
        XCTAssertEqual(m.datePrefix, "2026-07")
        XCTAssertTrue(m.base.contains("CHASE"), "机构名要进文件名：\(m.base)")
        XCTAssertFalse(m.base.contains("Columbus"), "地址行不许混进机构名：\(m.base)")

        // 抬头没有任何行业词（卡产品名）→ 抽不到就抽不到，回落通用名，绝不塞一个错机构名
        let noName = """
        Freedom Unlimited
        Account Summary
        Statement Date: 07/15/2026
        New Balance: $842.36
        """
        m = await ScenarioDetector.detect(url: fakeURL("Scan.pdf"), text: noName, src: "pdf-text", model: "")
        XCTAssertEqual(m.kind, .bankStatement)
        XCTAssertFalse(m.base.isEmpty)
        XCTAssertFalse(m.base.contains("Freedom"), "没有行业词就不该猜机构名：\(m.base)")
    }

    func testEnglishTravelDocuments() async {
        let flight = """
        UNITED AIRLINES
        Electronic Ticket Itinerary

        Booking Reference: KX7Q2M
        Passenger: GRAHAM/REILLY MR
        Route: SFO — NRT

        Flight UA 858
        Departure San Francisco, 18 June 2026 at 10:45
        Arrival Tokyo Narita, 19 June 2026 at 14:20
        """
        var m = await ScenarioDetector.detect(url: fakeURL("Untitled.pdf"), text: flight, src: "pdf-text", model: "")
        XCTAssertEqual(m.kind, .travel)
        XCTAssertEqual(m.datePrefix, "2026-06-18")
        XCTAssertTrue(m.base.contains("SFO-NRT"), "航段要进文件名：\(m.base)")
        XCTAssertTrue(m.base.contains("UNITED_AIRLINES"), "承运方要进文件名：\(m.base)")

        let inn = """
        Hilton Garden Inn Seattle Downtown
        Booking Confirmation

        Confirmation Number: 7781204
        Check-in: August 9, 2026
        Check-out: August 11, 2026
        """
        m = await ScenarioDetector.detect(url: fakeURL("download (4).pdf"), text: inn, src: "pdf-text", model: "")
        XCTAssertEqual(m.kind, .travel)
        XCTAssertEqual(m.datePrefix, "2026-08-09")
        XCTAssertTrue(m.base.contains("Hilton_Garden_Inn"), "酒店名要进文件名：\(m.base)")

        // 名字里没有行业词（Marriott / Emirates 这类）→ 留空，航段/日期照常给，绝不硬猜
        let hotel = """
        Marriott Downtown Seattle
        Booking Confirmation

        Confirmation Number: 8842119
        Guest: Reilly Graham
        Check-in: July 3, 2026 after 4:00 PM
        Check-out: July 6, 2026 before 11:00 AM
        Total for stay: $612.00
        """
        m = await ScenarioDetector.detect(url: fakeURL("Scanned Document.pdf"), text: hotel, src: "pdf-text", model: "")
        XCTAssertEqual(m.kind, .travel)
        XCTAssertEqual(m.datePrefix, "2026-07-03")
        XCTAssertFalse(m.base.isEmpty)
        XCTAssertFalse(m.base.contains("Downtown"), "没有行业词就不该猜机构名：\(m.base)")
    }

    func testEnglishContracts() async {
        let nda = """
        MUTUAL NON-DISCLOSURE AGREEMENT

        This Mutual Non-Disclosure Agreement (this "Agreement") is entered into
        Effective Date: March 12, 2026
        by and between Northwind Traders, Inc. and Acme Corporation.

        1. Confidential Information
        Each Disclosing Party may share information that is confidential.

        IN WITNESS WHEREOF, the parties have executed this Agreement.
        """
        var m = await ScenarioDetector.detect(url: fakeURL("Untitled.docx"), text: nda, src: "office", model: "")
        XCTAssertEqual(m.kind, .contract)
        XCTAssertEqual(m.datePrefix, "2026-03-12")
        XCTAssertTrue(m.base.contains("NON-DISCLOSURE"), "标题要进文件名：\(m.base)")

        let msa = """
        MASTER SERVICES AGREEMENT

        This Master Services Agreement (the "Agreement") is made by and between
        Ridgeline Studio LLC ("Provider") and Blue Bottle Coffee Co. ("Client").

        Effective Date: 2026-05-01
        Governing Law: State of Washington
        Signature: ______________________
        """
        m = await ScenarioDetector.detect(url: fakeURL("Document 2.docx"), text: msa, src: "office", model: "")
        XCTAssertEqual(m.kind, .contract)
        XCTAssertEqual(m.datePrefix, "2026-05-01")
        XCTAssertTrue(m.base.contains("MASTER_SERVICES_AGREEMENT"), "标题要进文件名：\(m.base)")
    }

    func testEnglishPapers() async {
        let arxiv = """
        Attention Is All You Need

        Ashish Vaswani, Noam Shazeer, Niki Parmar
        arXiv:1706.03762v5 [cs.CL]   Submitted 12 June 2017

        Abstract
        The dominant sequence transduction models are based on complex recurrent
        or convolutional neural networks in an encoder-decoder configuration.

        Keywords: attention, transformer, sequence modeling

        References
        [1] Bahdanau, D., Cho, K., and Bengio, Y.
        """
        var m = await ScenarioDetector.detect(url: fakeURL("download (7).pdf"), text: arxiv, src: "pdf-text", model: "")
        XCTAssertEqual(m.kind, .paper)
        XCTAssertEqual(m.datePrefix, "2017-06-12")
        XCTAssertTrue(m.base.contains("arXiv-1706.03762"), "arXiv id 要进文件名：\(m.base)")

        let doiPaper = """
        Deep Residual Learning for Image Recognition

        Kaiming He, Xiangyu Zhang, Shaoqing Ren, Jian Sun
        doi:10.1109/CVPR.2016.90
        Published: 15 March 2016

        Abstract
        Deeper neural networks are more difficult to train. We present a residual
        learning framework to ease the training of networks.

        Index Terms: computer vision, residual learning

        References
        [1] Simonyan, K. and Zisserman, A.
        """
        m = await ScenarioDetector.detect(url: fakeURL("Scan.pdf"), text: doiPaper, src: "pdf-text", model: "")
        XCTAssertEqual(m.kind, .paper)
        XCTAssertEqual(m.datePrefix, "2016-03-15")
        XCTAssertTrue(m.base.contains("paper"), "文件名要带 paper 标识：\(m.base)")
        XCTAssertEqual(m.signalStrength, 2, "DOI 是最强确定性信号")
    }

    func testEnglishIDDocument() async {
        let dl = """
        WASHINGTON
        DRIVER LICENSE

        Driver's License No: WDL12345678
        Surname: GRAHAM
        Given Names: REILLY JAMES
        Date of Birth: 04/11/1988
        Issuing Authority: Department of Licensing
        Expiration Date: 04/11/2030
        """
        let m = await ScenarioDetector.detect(url: fakeURL("IMG_0031.jpg"), text: dl, src: "image-ocr", model: "")
        XCTAssertEqual(m.kind, .idDoc)
        XCTAssertTrue(m.sensitive, "证件必须打敏感标")
        XCTAssertFalse(m.base.contains("WDL12345678"), "命名绝不写证件号：\(m.base)")
    }

    // 英文系统的截图文件名：新版 Screenshot … 与旧版 Screen Shot … 都要认
    func testEnglishScreenshotFilenames() async {
        for name in ["Screenshot 2026-06-18 at 14.32.01.png", "Screen Shot 2026-06-18 at 2.32.01 PM.png", "截屏2026-06-18 14.32.01.png"] {
            let m = await ScenarioDetector.detect(url: fakeURL(name), text: "", src: "image-ocr", model: "")
            XCTAssertEqual(m.kind, .screenshot, "截图文件名没被认出来：\(name)")
            // 12-09：没读出主题的系统截图不再提改名（原名已带日期时刻，改成「日期_截图」只会更差）
            XCTAssertFalse(m.renameReady, "没读出主题的系统截图不该提改名：\(name)")
        }
    }

    // 截图主题提示词：产出语言必须跟界面语言走（写死「中文短语」= 英文用户的英文截图也被起中文名），
    // 但指令正文保持中文——Qwen 对中文指令跟随更稳，其余 4 处提示词已裁决不翻。
    func testScreenshotPromptLanguageFollowsInterfaceLanguage() {
        let en = ScenarioDetector.screenshotTopicInstruction("en")
        let zh = ScenarioDetector.screenshotTopicInstruction("zh-Hans")
        XCTAssertTrue(en.contains("英文单词"), "英文界面要让模型产出英文短语")
        XCTAssertFalse(en.contains("中文短语"), "英文界面不该再要求中文短语")
        XCTAssertTrue(zh.contains("12字"), "中文界面保持原措辞")
        XCTAssertFalse(zh.contains("英文单词"))
        XCTAssertTrue(en.hasPrefix("下面是一张截图里"), "指令正文两种语言下都保持中文")
        XCTAssertTrue(en.contains("尽量直接使用文字里出现的词"), "英文短语要过 grounding，得先要求它复用原文的词")
    }

    // MARK: - 7. 中文零回归（样例取自 EmptyState.swift 的 SampleGen，只读不改）

    func testChineseInvoiceSampleUnchanged() async {
        let t = "上海宜家家居有限公司\n电子发票\n发票号码 24317000000123456\n开票日期：2026-06-18\n货物或应税劳务名称：BILLY 书柜\n价税合计（小写）¥1280.00\n纳税人识别号 91310000XXXXXXXX1A"
        let m = await ScenarioDetector.detect(url: fakeURL("扫描件_001.pdf"), text: t, src: "pdf-text", model: "")
        XCTAssertEqual(m.kind, .invoice)
        XCTAssertEqual(m.datePrefix, "2026-06-18")
        XCTAssertEqual(m.conf, .high)
        XCTAssertEqual(m.signalStrength, 4)
        XCTAssertTrue(m.base.contains("上海宜家家居有限公司"))
        XCTAssertTrue(m.base.contains("¥1280"))
        XCTAssertTrue(m.filingReady)
    }

    func testChinesePaymentSampleUnchanged() async {
        let t = "微信支付\n转账成功\n收款方：王律师\n金额 ¥3500.00\n支付时间 2026-06-20 14:32"
        let m = await ScenarioDetector.detect(url: fakeURL("新建文本文档.txt"), text: t, src: "text", model: "")
        XCTAssertEqual(m.kind, .payment)
        XCTAssertEqual(m.datePrefix, "2026-06-20")
        XCTAssertEqual(m.conf, .high)
        XCTAssertEqual(m.signalStrength, 3)
        XCTAssertTrue(m.base.contains("微信支付"))
        XCTAssertTrue(m.base.contains("¥3500"))
    }

    // 另两份样例（arXiv 论文 / 电子客票行程单）走的分支会调本地模型填槽，端到端断言会被模型输出污染，
    // 故只钉死「我改过的那几个确定性函数」的输出——零回归要证的正是它们。
    func testChinesePaperAndTicketSamplesKeepDeterministicExtraction() {
        let paper = "Attention Is All You Need\nAshish Vaswani, Noam Shazeer, Niki Parmar, Jakob Uszkoreit\narXiv:1706.03762\nAbstract\nThe dominant sequence transduction models are based on complex recurrent or convolutional neural networks...\nReferences\n[1] ..."
        XCTAssertEqual(ScenarioDetector.contentDate(paper, near: ["Submitted", "Published", "发表"]), "", "这份样例本来就没有日期，不能被新正则凭空造出来")

        let ticket = "电子客票行程单\n中国国航 CA1501\n北京首都 — 上海虹桥\n出发日期 2026-07-03 08:25\n座位 12A"
        XCTAssertEqual(ScenarioDetector.contentDate(ticket, near: ["开票日期", "开票", "日期"]), "2026-07-03")
        XCTAssertEqual(ScenarioDetector.invoiceTotal(ticket), "", "无中文金额锚点的中文票仍然留空")
        let parties = ScenarioDetector.invoiceParties(ticket)
        XCTAssertEqual(parties.buyer, "")
        XCTAssertEqual(parties.seller, "", "中文票抽不到两方时不能被英文路径顶上一个假名字")
    }

    func testChineseScenariosNotStolenByEnglishKeywords() async {
        // 含英文词的中文票据，判定必须还在原来的场景里
        let cnInvoice = "电子发票\n购买方：杭州某某科技有限公司\n开票日期：2026-06-18\n价税合计（小写）¥1280.00\nReceipt No. 8891"
        var m = await ScenarioDetector.detect(url: fakeURL("a.pdf"), text: cnInvoice, src: "pdf-text", model: "")
        XCTAssertEqual(m.kind, .invoice)

        let cnPayment = "支付宝\n交易成功\n金额 ¥128.00\n交易时间 2026-06-18 10:02\nReceipt: 2026061810"
        m = await ScenarioDetector.detect(url: fakeURL("b.png"), text: cnPayment, src: "image-ocr", model: "")
        XCTAssertEqual(m.kind, .payment, "裸 Receipt 不许把中文付款凭证抢到发票场景")

        let cnStatement = "招商银行\n信用卡账单\n账单周期 2026-05-01 至 2026-05-31\n本期应还 ¥3,201.55"
        m = await ScenarioDetector.detect(url: fakeURL("c.pdf"), text: cnStatement, src: "pdf-text", model: "")
        XCTAssertEqual(m.kind, .bankStatement)
        XCTAssertEqual(m.datePrefix, "2026-05")
    }

    // MARK: - 8. grounding：英文路径的已知边界（只记录，不改共享函数）

    // 英文截图主题要过 grounded()：整串原样出现、或任意「两个相邻的词」原样出现，才算有据。
    // 这比中文路径（最长公共子串 ≥50%）严，但只要短语里复用了原文的一个二元词组就能过——
    // 截图提示词里因此明确要求「尽量直接使用文字里出现的词」。判定本身没动（grounded 是共享函数）。
    func testEnglishGroundingAcceptsPhrasesThatReuseWordsFromTheText() {
        let ocr = "Slack thread about deployment rollback with the platform team"
        XCTAssertTrue(ScenarioDetector.grounded("Slack", in: ocr), "单词原样出现即有据")
        XCTAssertTrue(ScenarioDetector.grounded("Slack thread deployment", in: ocr), "相邻二元组 slack thread 原样出现")
        XCTAssertTrue(ScenarioDetector.grounded("deployment rollback plan", in: ocr), "相邻二元组 deployment rollback 原样出现")
        XCTAssertFalse(ScenarioDetector.grounded("deployment discussion", in: ocr), "没有任何相邻二元组原样出现 → 判无据")
        XCTAssertFalse(ScenarioDetector.grounded("quarterly revenue chart", in: ocr), "编造的主题必须被拦下")
    }
}
