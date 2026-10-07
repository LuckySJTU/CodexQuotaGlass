import XCTest
@testable import CodexQuotaKit

final class CodexAccountInfoTests: XCTestCase {
  func testPro500AliasesMapToUltra() {
    let aliases = [
      "pro_500",
      "pro50x",
      "chatgpt-pro-500-monthly",
      "pro_ultra",
      "ultra",
    ]

    for alias in aliases {
      let kind = CodexAccountInfo.subscriptionKind(
        planType: "pro",
        subscriptionPlan: alias,
        workspaceType: nil,
        hasActiveSubscription: true
      )
      XCTAssertEqual(kind, .pro50x, alias)
      XCTAssertEqual(kind.displayName, "GPT Ultra", alias)
    }
  }

  func testPro200AliasesMapToMax() {
    let aliases = [
      "pro_200",
      "pro20x",
      "chatgpt-pro-200-monthly",
      "pro_max",
      "max",
    ]

    for alias in aliases {
      let kind = CodexAccountInfo.subscriptionKind(
        planType: "pro",
        subscriptionPlan: alias,
        workspaceType: nil,
        hasActiveSubscription: true
      )
      XCTAssertEqual(kind, .pro20x, alias)
      XCTAssertEqual(kind.displayName, "GPT Max", alias)
    }
  }

  func testGenericProRemainsMaxForExistingAccounts() {
    let kind = CodexAccountInfo.subscriptionKind(
      planType: "pro",
      subscriptionPlan: "chatgptpro",
      workspaceType: nil,
      hasActiveSubscription: true
    )

    XCTAssertEqual(kind, .pro20x)
    XCTAssertEqual(kind.displayName, "GPT Max")
    XCTAssertEqual(kind.canonicalPlanToken, "pro20x")
  }

  func testUltrafastFeatureMapsGenericProToUltra() {
    let kind = CodexAccountInfo.subscriptionKind(
      planType: "pro",
      subscriptionPlan: "chatgptpro",
      workspaceType: nil,
      hasActiveSubscription: true,
      features: ["gpt6_astra_ultrafast"]
    )

    XCTAssertEqual(kind, .pro50x)
    XCTAssertEqual(kind.displayName, "GPT Ultra")
    XCTAssertEqual(kind.canonicalPlanToken, "pro50x")
  }

  func testEnterpriseUltrafastDoesNotLookLikePersonalUltra() {
    let kind = CodexAccountInfo.subscriptionKind(
      planType: "enterprise",
      subscriptionPlan: nil,
      workspaceType: "enterprise",
      hasActiveSubscription: true,
      features: ["gpt6_astra_ultrafast"]
    )

    XCTAssertEqual(kind, .enterprise)
    XCTAssertEqual(kind.displayName, "GPT企业")
  }
}
