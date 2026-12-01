import SwiftUI

struct BudgetView: View {
    @Environment(LedgerSession.self) private var store
    @Environment(AppSession.self) private var app
    @Binding var month: BudgetMonth
    let openYearlyPlan: () -> Void
    var body: some View {
        let plan = store.snapshot.annualPlan(year: month.year)
        let whole = try? store.snapshot.wholeBudget(month: month)
        let overview = plan == nil ? store.snapshot.overview(month: month) : whole?.categories ?? []
        let hasPlan = plan != nil || overview.contains { ($0.annual ?? 0) > 0 }
        let totals = whole?.total ?? BudgetAmounts(
            allocation: overview.reduce(0) { $0 + $1.allocation },
            carryover: overview.reduce(0) { $0 + $1.carryover },
            spent: overview.reduce(0) { $0 + $1.spent }
        )

        List {
            if !store.snapshot.issues.isEmpty {
                Section {
                    NavigationLink { SyncReviewList() } label: {
                        Label("Changes need review", systemImage: "exclamationmark.triangle")
                    }
                }
            }
            Section {
                MonthSelector(month: $month)
                if plan != nil && whole == nil {
                    ContentUnavailableView("Couldn't calculate this budget", systemImage: "exclamationmark.triangle", description: Text("Your entries are preserved. Review the yearly plan before continuing."))
                } else if hasPlan {
                    RemainingAmount(amount: totals.remaining, large: true)
                        .padding(.vertical, 10)
                    BudgetSupportingAmounts(amounts: totals, allocationLabel: plan == nil ? String(localized: "Monthly budget") : String(localized: "Assigned this month"))
                        .padding(.vertical, 4)
                } else {
                    ContentUnavailableView {
                        Label("Set your yearly budget", systemImage: "chart.pie")
                    } description: {
                        Text("Set your yearly budget, then assign the full amount to categories.")
                    } actions: {
                        Button("Set Up Budget", action: openYearlyPlan)
                            .accessibilityIdentifier("budget.setup")
                    }
                }
            }
            let categories = overview.filter { $0.id != plan?.freeCategoryID }
            if !categories.isEmpty || (whole?.unbudgeted.remaining ?? 0) < 0 {
                Section {
                    ForEach(categories) { item in
                        NavigationLink {
                            CategoryDetailView(categoryID: item.id, month: month)
                        } label: {
                            CategoryBudgetRow(item: item, name: store.snapshot.displayName(for: item.category, year: month.year))
                        }
                        .accessibilityIdentifier("category-\(item.category.name)")
                    }
                    if let whole, whole.unbudgeted.remaining < 0 {
                        NavigationLink { UnbudgetedSpendingView(month: month) } label: {
                            LabeledContent("Unbudgeted spending") {
                                Text(Money.format(-whole.unbudgeted.spent)).foregroundStyle(ListRowForeground(AmountColors.negative))
                                    .monospacedDigit().accessibilityIdentifier("budget.unbudgeted.spent")
                            }
                        }.accessibilityIdentifier("budget.unbudgeted")
                    }
                } header: {
                    Text("Categories")
                }
            }
            if hasPlan {
                Section {
                    if let whole, whole.unallocated > 0 {
                        LabeledContent("Unallocated this year") {
                            Text(Money.format(whole.unallocated)).monospacedDigit()
                                .accessibilityIdentifier("budget.unallocated")
                        }
                        Button("Allocate Budget", action: openYearlyPlan)
                            .accessibilityIdentifier("budget.allocate")
                    } else {
                        Button("Yearly Plan", action: openYearlyPlan)
                            .accessibilityIdentifier("budget.yearly-plan")
                    }
                }
            }
        }
        .listSectionSpacing(16)
        .navigationTitle("Budget")
        .refreshable { await app.synchronize() }
    }
}

private struct BudgetSupportingAmounts: View {
    let amounts: BudgetAmounts
    let allocationLabel: String
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize {
                HStack(alignment: .top, spacing: 16) {
                    metric(allocationLabel, amount: amounts.allocation, color: .primary)
                    Spacer(minLength: 0)
                    metric("Carried forward", amount: amounts.carryover, color: AmountColors.remaining(amounts.carryover))
                    Spacer(minLength: 0)
                    metric("Your spending", amount: -amounts.spent, color: AmountColors.negative)
                }
            }
            VStack(spacing: 8) {
                LabeledContent(allocationLabel, value: Money.format(amounts.allocation))
                LabeledContent("Carried forward") {
                    Text(Money.format(amounts.carryover)).foregroundStyle(AmountColors.remaining(amounts.carryover))
                }
                LabeledContent("Your spending") {
                    Text(Money.format(-amounts.spent)).foregroundStyle(AmountColors.negative)
                }
            }
        }
    }

    private func metric(_ title: String, amount: Int64, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(Money.format(amount)).font(.subheadline).monospacedDigit().foregroundStyle(color)
        }
        .fixedSize(horizontal: true, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

private struct CategoryBudgetRow: View {
    let item: CategoryBudget
    let name: String
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if typeSize.isAccessibilitySize {
                nameAndSpending
                balance
            } else {
                HStack(alignment: .firstTextBaseline) {
                    nameAndSpending
                    Spacer(minLength: 8)
                    balance
                }
            }
            if item.annual != nil && item.available > 0 {
                ProgressView(value: min(Double(item.spent), Double(item.available)), total: Double(item.available))
                    .tint(item.remaining < 0 ? AmountColors.negative : .secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
    private var nameAndSpending: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).foregroundStyle(ListRowForeground(.primary))
            Text(item.annual == nil
                 ? "\(Money.format(item.spent)) spent · No yearly budget"
                 : "\(Money.format(item.spent)) spent of \(Money.format(item.available)) available")
                .font(.caption).foregroundStyle(ListRowForeground(.secondary))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
    private var balance: some View {
        VStack(alignment: typeSize.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
            if item.annual != nil || item.remaining < 0 {
                Text(Money.format(abs(item.remaining)))
                    .font(.headline).monospacedDigit()
                    .foregroundStyle(ListRowForeground(AmountColors.remaining(item.remaining)))
                Text(item.remaining < 0 ? "over budget" : "left")
                    .font(.caption).foregroundStyle(ListRowForeground(AmountColors.remaining(item.remaining)))
            } else {
                Text("Set budget").font(.subheadline).foregroundStyle(ListRowForeground(.secondary))
            }
        }
    }
}

struct CategoryDetailView: View {
    @Environment(LedgerSession.self) private var store
    let categoryID: UUID
    let month: BudgetMonth

    private var category: CategoryValue? { store.snapshot.categories.first { $0.id == categoryID } }
    private var item: CategoryBudget? { store.snapshot.overview(month: month).first { $0.id == categoryID } }
    private var expenses: [ExpenseValue] {
        store.snapshot.expenses.filter { !$0.isIncome && $0.categoryID == categoryID && $0.day.year == month.year && $0.day.month == month.month }
    }

    var body: some View {
        List {
            if let item, let category {
                Section(month.title) {
                    if store.snapshot.annualPlan(year: month.year) != nil && item.annual == nil {
                        Text("No budget assigned to this category.").foregroundStyle(.secondary)
                    } else {
                        if item.annual != nil || item.spent > 0 { RemainingAmount(amount: item.remaining) }
                        LabeledContent("Monthly allocation", value: Money.format(item.allocation))
                        LabeledContent("Carried forward", value: Money.format(item.carryover))
                    }
                    LabeledContent("Your spending") {
                        Text(Money.format(-item.spent)).foregroundStyle(AmountColors.negative)
                    }
                    NavigationLink("Edit Yearly Allocation") { CategoryEditor(category: category, year: month.year) }
                }
                Section("Expenses") {
                    if expenses.isEmpty {
                        Text("No expenses this month").foregroundStyle(.secondary)
                    } else {
                        ForEach(expenses) { expense in
                            NavigationLink {
                                ExpenseDetailView(expenseID: expense.id)
                            } label: { ExpenseRow(expense: expense, category: store.snapshot.displayName(for: category, year: month.year)) }
                        }
                    }
                }
            }
        }
        .navigationTitle(category.map { store.snapshot.displayName(for: $0, year: month.year) } ?? String(localized: "Category"))
    }
}

struct UnbudgetedSpendingView: View {
    @Environment(LedgerSession.self) private var store
    let month: BudgetMonth
    private var result: BudgetAmounts? { (try? store.snapshot.wholeBudget(month: month))?.unbudgeted }
    private var expenses: [ExpenseValue] {
        let allocated = Set(store.snapshot.annualPlan(year: month.year)?.allocations.map(\.categoryID) ?? [])
        return store.snapshot.expenses.filter { !$0.isIncome && $0.day.year == month.year && $0.day.month == month.month && !allocated.contains($0.categoryID) }
    }
    var body: some View {
        List {
            if let result {
                Section {
                    LabeledContent("Spent this month", value: Money.format(-result.spent))
                    LabeledContent("Spent this year through this month", value: Money.format(result.remaining))
                } header: {
                    Text(month.title)
                } footer: {
                    Text("Spending without a category budget reduces the overall budget balance. Assign a budget to a category to track that spending against its own allocation.")
                }
            }
            Section("Expenses Without a Budget") {
                if expenses.isEmpty { Text("No unbudgeted expenses this month").foregroundStyle(.secondary) }
                ForEach(expenses) { e in
                    NavigationLink { ExpenseDetailView(expenseID: e.id) } label: {
                        ExpenseRow(expense: e, category: store.snapshot.categories.first { $0.id == e.categoryID }.map { store.snapshot.displayName(for: $0, year: e.day.year) } ?? String(localized: "Uncategorized"))
                    }
                }
            }
        }.navigationTitle("Unbudgeted Spending")
    }
}
