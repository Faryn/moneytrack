import Foundation

protocol LedgerReadModel {
    var categories: [CategoryValue] { get }
    var archivedCategoryIDs: Set<UUID> { get }
    var budgets: [YearBudgetValue] { get }
    var expenses: [ExpenseValue] { get }
    var annualPlans: [AnnualBudgetPlan] { get }
    var sharedExpenses: [SharedExpenseValue] { get }
    var repayments: [RepaymentValue] { get }
}

extension LedgerReadModel {
    var activeCategories: [CategoryValue] {
        categories.filter { !archivedCategoryIDs.contains($0.id) }
    }

    func budget(for categoryID: UUID, year: Int) -> YearBudgetValue? {
        if let plan = annualPlan(year: year) {
            return plan.allocations.first { $0.categoryID == categoryID }.map {
                YearBudgetValue(id: categoryID, categoryID: categoryID, year: year, amount: $0.amount)
            }
        }
        return budgets.first { $0.categoryID == categoryID && $0.year == year }
    }

    func overview(month: BudgetMonth) -> [CategoryBudget] {
        if let plan = annualPlan(year: month.year) {
            return
                (try? AnnualBudgetCalculator.overview(
                    plan, month: month, categories: activeCategories, expenses: expenses
                ).categories) ?? []
        }
        return activeCategories.map {
            BudgetCalculator.category(
                $0, month: month, annual: budget(for: $0.id, year: month.year)?.amount, expenses: expenses)
        }
    }

    func suggestedCategory(description: String) -> UUID? {
        let normalized = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        return expenses.first {
            $0.description.compare(normalized, options: [.caseInsensitive, .diacriticInsensitive])
                == .orderedSame
        }?.categoryID
    }

    var sharingConnections: [SharingConnection] {
        let all = sharedExpenses.compactMap(\.connection) + repayments.map(\.connection)
        return Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }).values.sorted {
            $0.otherName < $1.otherName
        }
    }
    func sharedBalance(_ connection: UUID, excludingRepayment: UUID? = nil) throws -> Int64 {
        try SharedMath.summarize(
            expenses: sharedExpenses.filter {
                !$0.deleted && $0.status == "accepted" && $0.connection?.id == connection
            }.map { try $0.amounts },
            repayments: repayments.filter { $0.connectionID == connection && $0.id != excludingRepayment }
                .map { RepaymentAmounts(amount: $0.amount, paidByUser: $0.paidByUser) }
        ).balance
    }

    func annualPlan(year: Int) -> AnnualBudgetPlan? { annualPlans.first { $0.year == year } }
    func wholeBudget(month: BudgetMonth) throws -> AnnualBudgetOverview? {
        try annualPlan(year: month.year).map {
            try AnnualBudgetCalculator.overview(
                $0, month: month, categories: activeCategories, expenses: expenses)
        }
    }
    func legacyAllocations(year: Int) -> [CategoryAllocation] {
        budgets.filter { $0.year == year && $0.amount > 0 }.map {
            CategoryAllocation(categoryID: $0.categoryID, amount: $0.amount)
        }
    }
    func displayName(for category: CategoryValue, year: Int) -> String {
        if let plan = annualPlan(year: year) {
            return category.id == plan.freeCategoryID ? String(localized: "Uncategorized") : category.name
        }
        // Before a plan exists, the default bucket uses the canonical stored name.
        let hasLegacyBudget = budgets.contains {
            $0.categoryID == category.id && $0.year == year && $0.amount > 0
        }
        return category.name == "Uncategorized" && !hasLegacyBudget
            ? String(localized: "Uncategorized") : category.name
    }
}
