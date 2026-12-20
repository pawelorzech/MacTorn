import XCTest
@testable import MacTorn

final class StockHoldingTests: XCTestCase {

    // Real Torn API shape: transactions is a dict keyed by transaction_id, NOT an array.
    // Previously the decoder accepted only arrays, silently swallowed the failure via try?,
    // and totalCostBasis returned $0 for every holding in production.
    func testStockHolding_decodesTransactionsAsDictKeyedByTxnId() throws {
        let json: [String: Any] = [
            "stock_id": 1,
            "total_shares": 10000,
            "transactions": [
                "1234": ["shares": 5000, "bought_price": 500, "time_bought": 1700000000],
                "1235": ["shares": 5000, "bought_price": 600, "time_bought": 1700100000]
            ]
        ]

        let data = try JSONSerialization.data(withJSONObject: json)
        let stock = try JSONDecoder().decode(StockHolding.self, from: data)

        XCTAssertEqual(stock.stockId, 1)
        XCTAssertEqual(stock.totalShares, 10000)
        XCTAssertEqual(stock.transactions?.count, 2)
        XCTAssertEqual(stock.totalCostBasis, 5_500_000)
    }

    // Defensive fallback: if Torn ever returns an array, we still decode it.
    func testStockHolding_decodesTransactionsAsArrayFallback() throws {
        let json: [String: Any] = [
            "stock_id": 1,
            "total_shares": 10000,
            "transactions": [
                ["shares": 5000, "bought_price": 500, "time_bought": 1700000000],
                ["shares": 5000, "bought_price": 600, "time_bought": 1700100000]
            ]
        ]

        let data = try JSONSerialization.data(withJSONObject: json)
        let stock = try JSONDecoder().decode(StockHolding.self, from: data)

        XCTAssertEqual(stock.transactions?.count, 2)
        XCTAssertEqual(stock.totalCostBasis, 5_500_000)
    }

    func testStockHolding_decodesWithoutTransactions() throws {
        let json: [String: Any] = [
            "stock_id": 25,
            "total_shares": 0
        ]

        let data = try JSONSerialization.data(withJSONObject: json)
        let stock = try JSONDecoder().decode(StockHolding.self, from: data)

        XCTAssertEqual(stock.stockId, 25)
        XCTAssertEqual(stock.totalShares, 0)
        XCTAssertNil(stock.transactions)
        XCTAssertEqual(stock.totalCostBasis, 0)
    }

    func testStockHolding_dictionaryDecodedTransactionsHaveDeterministicEquality() throws {
        let jsonOrderA = """
        {
            "stock_id": 7,
            "total_shares": 15000,
            "transactions": {
                "txn_b": {"shares": 5000, "bought_price": 600, "time_bought": 1700100000},
                "txn_a": {"shares": 5000, "bought_price": 500, "time_bought": 1700000000},
                "txn_c": {"shares": 5000, "bought_price": 500, "time_bought": 1700000000}
            }
        }
        """
        let jsonOrderB = """
        {
            "stock_id": 7,
            "total_shares": 15000,
            "transactions": {
                "txn_c": {"shares": 5000, "bought_price": 500, "time_bought": 1700000000},
                "txn_a": {"shares": 5000, "bought_price": 500, "time_bought": 1700000000},
                "txn_b": {"shares": 5000, "bought_price": 600, "time_bought": 1700100000}
            }
        }
        """
        let jsonDifferent = """
        {
            "stock_id": 7,
            "total_shares": 15000,
            "transactions": {
                "txn_b": {"shares": 5000, "bought_price": 601, "time_bought": 1700100000},
                "txn_a": {"shares": 5000, "bought_price": 500, "time_bought": 1700000000},
                "txn_c": {"shares": 5000, "bought_price": 500, "time_bought": 1700000000}
            }
        }
        """

        let decoder = JSONDecoder()
        let first = try decoder.decode(StockHolding.self, from: Data(jsonOrderA.utf8))
        let second = try decoder.decode(StockHolding.self, from: Data(jsonOrderB.utf8))
        let different = try decoder.decode(StockHolding.self, from: Data(jsonDifferent.utf8))

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.transactions, second.transactions)
        XCTAssertEqual(first.transactions?.map(\.timeBought), [1700000000, 1700000000, 1700100000])
        XCTAssertNotEqual(first, different)
    }

    func testAssetModels_conformToEquatable() {
        let moneyA = MoneyData(cash: 100, vault: 200, points: 10, tokens: 2, cayman: 500, cityBankAmount: 1000, cityBankTimeLeft: 300)
        let moneyB = MoneyData(cash: 100, vault: 200, points: 10, tokens: 2, cayman: 500, cityBankAmount: 1000, cityBankTimeLeft: 300)
        let moneyC = MoneyData(cash: 101, vault: 200, points: 10, tokens: 2, cayman: 500, cityBankAmount: 1000, cityBankTimeLeft: 300)
        XCTAssertEqual(moneyA, moneyB)
        XCTAssertNotEqual(moneyA, moneyC)

        let propA = PropertyInfo(id: 1, propertyType: "Private Island", status: "Owned by you", cost: 500_000_000, marketprice: 450_000_000, happy: 5025, rented: false, rentDaysLeft: nil)
        let propB = PropertyInfo(id: 1, propertyType: "Private Island", status: "Owned by you", cost: 500_000_000, marketprice: 450_000_000, happy: 5025, rented: false, rentDaysLeft: nil)
        let propC = PropertyInfo(id: 1, propertyType: "Private Island", status: "Owned by you", cost: 500_000_000, marketprice: 450_000_000, happy: 5025, rented: true, rentDaysLeft: 10)
        XCTAssertEqual(propA, propB)
        XCTAssertNotEqual(propA, propC)

        let txnA = StockTransaction(shares: 1000, boughtPrice: 500, timeBought: 1700000000)
        let txnB = StockTransaction(shares: 1000, boughtPrice: 500, timeBought: 1700000000)
        let txnC = StockTransaction(shares: 1000, boughtPrice: 501, timeBought: 1700000000)
        XCTAssertEqual(txnA, txnB)
        XCTAssertNotEqual(txnA, txnC)
    }
}
