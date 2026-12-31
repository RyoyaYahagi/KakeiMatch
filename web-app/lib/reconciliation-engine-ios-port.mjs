// Generated from repository src/lib/reconciliation-engine.ts and assignment.ts (rule 1.2.5); see test/data-build-reconciliation.mjs. Direct merchant evidence is an intentional stronger Web gate.

// src/lib/assignment.ts
function emptyAssignment() {
  return { total: 0, assignment: [] };
}
function hungarian(cost) {
  const size = cost.length;
  if (size === 0) return [];
  const u = new Array(size + 1).fill(0);
  const v = new Array(size + 1).fill(0);
  const p = new Array(size + 1).fill(0);
  const way = new Array(size + 1).fill(0);
  const infinity = Number.MAX_SAFE_INTEGER;
  for (let row = 1; row <= size; row += 1) {
    p[0] = row;
    let currentColumn = 0;
    const minv = new Array(size + 1).fill(infinity);
    const used = new Array(size + 1).fill(false);
    do {
      used[currentColumn] = true;
      const currentRow = p[currentColumn];
      let delta = infinity;
      let nextColumn = 0;
      const costRow = cost[currentRow - 1];
      for (let column = 1; column <= size; column += 1) {
        if (used[column]) continue;
        const reduced = costRow[column - 1] - u[currentRow] - v[column];
        if (reduced < minv[column]) {
          minv[column] = reduced;
          way[column] = currentColumn;
        }
        if (minv[column] < delta) {
          delta = minv[column];
          nextColumn = column;
        }
      }
      for (let column = 0; column <= size; column += 1) {
        if (used[column]) {
          u[p[column]] = u[p[column]] + delta;
          v[column] = v[column] - delta;
        } else {
          minv[column] = minv[column] - delta;
        }
      }
      currentColumn = nextColumn;
    } while (p[currentColumn] !== 0);
    do {
      const previousColumn = way[currentColumn];
      p[currentColumn] = p[previousColumn];
      currentColumn = previousColumn;
    } while (currentColumn !== 0);
  }
  const assignment = new Array(size).fill(-1);
  for (let column = 1; column <= size; column += 1) {
    if (p[column] > 0) assignment[p[column] - 1] = column - 1;
  }
  return assignment;
}
function maxWeightFor(weights, rows, columns) {
  if (rows.length === 0 || columns.length === 0) return emptyAssignment();
  const size = Math.max(rows.length, columns.length);
  const maximum = 1e6;
  const cost = Array.from({ length: size }, (_, rowIndex) => Array.from({ length: size }, (_2, columnIndex) => {
    const weight = rowIndex < rows.length && columnIndex < columns.length ? weights[rows[rowIndex]][columns[columnIndex]] : 0;
    return maximum - weight;
  }));
  const square = hungarian(cost);
  const assignment = new Array(rows.length).fill(-1);
  let total = 0;
  for (let rowIndex = 0; rowIndex < rows.length; rowIndex += 1) {
    const columnIndex = square[rowIndex] ?? -1;
    if (columnIndex < 0 || columnIndex >= columns.length) continue;
    const weight = weights[rows[rowIndex]][columns[columnIndex]];
    if (weight <= 0) continue;
    assignment[rowIndex] = columns[columnIndex];
    total += weight;
  }
  return { total, assignment };
}
function maximumWeightAssignment(weights) {
  if (weights.length === 0 || (weights[0]?.length ?? 0) === 0) return emptyAssignment();
  const rows = weights.map((_, index) => index);
  const columns = (weights[0] ?? []).map((_, index) => index);
  return maxWeightFor(weights, rows, columns);
}
function lexicographicMaximumAssignment(weights, rowOrder, columnOrder) {
  if (weights.length === 0) return [];
  const columnCount = weights[0]?.length ?? 0;
  if (columnCount === 0) return new Array(weights.length).fill(-1);
  if (rowOrder.length !== weights.length) throw new Error("assignment_row_order_incomplete");
  const total = maximumWeightAssignment(weights).total;
  const assignment = new Array(weights.length).fill(-1);
  const decided = /* @__PURE__ */ new Set();
  const usedColumns = /* @__PURE__ */ new Set();
  let fixedWeight = 0;
  for (const row of rowOrder) {
    if (row < 0 || row >= weights.length) throw new Error("assignment_row_out_of_range");
    let chosen = -1;
    for (const column of columnOrder) {
      if (column < 0 || column >= columnCount || usedColumns.has(column)) continue;
      const weight = weights[row][column];
      if (weight <= 0) continue;
      const remainingRows = Array.from({ length: weights.length }, (_, index) => index).filter((index) => index !== row && !decided.has(index));
      const remainingColumns = Array.from({ length: columnCount }, (_, index) => index).filter((index) => index !== column && !usedColumns.has(index));
      const remaining = maxWeightFor(weights, remainingRows, remainingColumns).total;
      if (fixedWeight + weight + remaining === total) {
        chosen = column;
        break;
      }
    }
    if (chosen >= 0) {
      assignment[row] = chosen;
      usedColumns.add(chosen);
      fixedWeight += weights[row][chosen];
    } else {
      const remainingRows = Array.from({ length: weights.length }, (_, index) => index).filter((index) => index !== row && !decided.has(index));
      const remainingColumns = Array.from({ length: columnCount }, (_, index) => index).filter((index) => !usedColumns.has(index));
      const remaining = maxWeightFor(weights, remainingRows, remainingColumns).total;
      if (fixedWeight + remaining !== total) throw new Error("assignment_tie_break_infeasible");
    }
    decided.add(row);
  }
  return assignment;
}

// src/lib/reconciliation-engine.ts
var RECONCILIATION_RULE_VERSION = "1.2.5";
var RECONCILIATION_RULES = {
  candidateDateWindowDays: 7,
  autoMatchDateWindowDays: 2,
  amountToleranceAbsoluteYen: 100,
  amountToleranceRatio: 0.03,
  candidateMerchantSimilarity: 0.7,
  autoMatchMerchantSimilarity: 0.72,
  amountWeight: 0.55,
  dateWeight: 0.15,
  merchantWeight: 0.05,
  // At equal amounts, source evidence outweighs the full date/merchant variation.
  paymentSourceWeight: 0.25,
  autoMatchAmountWeight: 0.55,
  autoMatchDateWeight: 0.25,
  autoMatchMerchantWeight: 0.2,
  autoMatchScore: 0.88,
  autoMatchMargin: 0.15,
  candidatesPerStatement: 3
};
var GENERAL_SEPARATOR = /[-‐‑‒–—―・,，.．/／\\:：;；|｜_＿()（）[\]［］{}｛｝「」『』【】]+/gu;
var CORPORATE_FORM = /^(?:株式会社|\(株\)|カブシキガイシャ)|(?:株式会社|\(株\)|カブシキガイシャ)$/u;
function normalizeReconciliationMerchant(merchant) {
  let normalized = merchant.normalize("NFKC").trim().replace(/[A-Z]/g, (letter) => letter.toLowerCase()).replace(/[\p{Z}\s]+/gu, "");
  for (let pass = 0; pass < 2; pass += 1) {
    const withoutForm = normalized.replace(CORPORATE_FORM, "");
    if (withoutForm === normalized) break;
    normalized = withoutForm;
  }
  return normalized.replace(GENERAL_SEPARATOR, "").replace(/^visa国内利用vs/u, "");
}
function bigrams(value) {
  const chars = Array.from(value);
  const result = /* @__PURE__ */ new Set();
  for (let i = 0; i + 1 < chars.length; i += 1) result.add(chars[i] + chars[i + 1]);
  return result;
}
function normalizeCandidateMerchant(merchant) {
  return normalizeReconciliationMerchant(merchant).replace(
    /[\u3041-\u3096\u309d\u309e]/gu,
    (kana) => String.fromCodePoint(kana.codePointAt(0) + 96)
  );
}
function reconciliationMerchantSimilarity(left, right) {
  const a = normalizeReconciliationMerchant(left);
  const b = normalizeReconciliationMerchant(right);
  if (a.length === 0 || b.length === 0) return 0;
  if (a === b) return 1;
  const aBigrams = bigrams(a);
  const bBigrams = bigrams(b);
  if (aBigrams.size === 0 || bBigrams.size === 0) return 0;
  let intersection = 0;
  for (const item of aBigrams) if (bBigrams.has(item)) intersection += 1;
  return 2 * intersection / (aBigrams.size + bBigrams.size);
}
function merchantAliasKey(left, right) {
  const normalized = [normalizeReconciliationMerchant(left), normalizeReconciliationMerchant(right)].sort();
  return `${normalized[0]}\0${normalized[1]}`;
}
function utcDay(date) {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(date)) return null;
  const time = Date.parse(`${date}T00:00:00.000Z`);
  if (!Number.isFinite(time) || new Date(time).toISOString().slice(0, 10) !== date) return null;
  return Math.floor(time / 864e5);
}
function safeAmount(amount) {
  return Number.isSafeInteger(amount) && amount >= 0;
}
function scoreCandidate(input) {
  const amountTolerance = Math.max(
    RECONCILIATION_RULES.amountToleranceAbsoluteYen,
    input.statementAmountYen * RECONCILIATION_RULES.amountToleranceRatio
  );
  const amountScore = input.amountExact ? 1 : Math.max(0, 1 - input.amountDeltaYen / amountTolerance);
  const dateScore = 1 - input.dateDistanceDays / (RECONCILIATION_RULES.candidateDateWindowDays + 1);
  const merchantScore = input.aliasMatch ? 1 : input.merchantSimilarity;
  const autoMerchantScore = input.aliasMatch ? 1 : input.autoMerchantSimilarity;
  const round = (score) => Math.round(score * 1e6) / 1e6;
  return {
    score: round(amountScore * RECONCILIATION_RULES.amountWeight + dateScore * RECONCILIATION_RULES.dateWeight + merchantScore * RECONCILIATION_RULES.merchantWeight + Number(input.samePaymentSource) * RECONCILIATION_RULES.paymentSourceWeight),
    // Keep automatic confidence conservative, independently of the review candidate ranking.
    autoScore: round(amountScore * RECONCILIATION_RULES.autoMatchAmountWeight + dateScore * RECONCILIATION_RULES.autoMatchDateWeight + autoMerchantScore * RECONCILIATION_RULES.autoMatchMerchantWeight)
  };
}
function margin(top, second) {
  return top ? top.autoScore - (second?.autoScore ?? 0) : 0;
}
var utf8Encoder = new TextEncoder();
function compareUtf8(left, right) {
  const a = utf8Encoder.encode(left);
  const b = utf8Encoder.encode(right);
  const length = Math.min(a.length, b.length);
  for (let index = 0; index < length; index += 1) {
    if (a[index] !== b[index]) return a[index] - b[index];
  }
  return a.length - b.length;
}
function reviewAssignmentWeight(candidate) {
  return Math.round(candidate.score * 1e6);
}
function computeReviewAssignment(statements, allByStatement, matchedStatements, matchedReceipts, manualStatementIds) {
  const rows = statements.filter((statement) => statement.kind === "purchase" && !matchedStatements.has(statement.statementTransactionId) && !manualStatementIds?.has(statement.statementTransactionId)).map((statement) => statement.statementTransactionId).filter((statementId) => (allByStatement.get(statementId) ?? []).some((candidate) => !matchedReceipts.has(candidate.receiptId))).sort(compareUtf8);
  const columnIds = /* @__PURE__ */ new Set();
  for (const statementId of rows) {
    for (const candidate of allByStatement.get(statementId) ?? []) {
      if (!matchedReceipts.has(candidate.receiptId)) columnIds.add(candidate.receiptId);
    }
  }
  const columns = [...columnIds].sort(compareUtf8);
  const assignment = /* @__PURE__ */ new Map();
  if (rows.length === 0 || columns.length === 0) return assignment;
  const rowIndex = new Map(rows.map((id, index) => [id, index]));
  const columnIndex = new Map(columns.map((id, index) => [id, index]));
  const weights = rows.map(() => new Array(columns.length).fill(0));
  for (const statementId of rows) {
    for (const candidate of allByStatement.get(statementId) ?? []) {
      if (matchedReceipts.has(candidate.receiptId)) continue;
      const column = columnIndex.get(candidate.receiptId);
      if (column === void 0) continue;
      weights[rowIndex.get(statementId)][column] = reviewAssignmentWeight(candidate);
    }
  }
  const rowCount = rows.length;
  const columnCount = columns.length;
  const adjacency = Array.from({ length: rowCount + columnCount }, () => []);
  for (let row = 0; row < rowCount; row += 1) {
    for (let column = 0; column < columnCount; column += 1) {
      if ((weights[row]?.[column] ?? 0) <= 0) continue;
      adjacency[row].push(rowCount + column);
      adjacency[rowCount + column].push(row);
    }
  }
  const visited = new Array(rowCount + columnCount).fill(false);
  for (let start = 0; start < rowCount + columnCount; start += 1) {
    if (visited[start] || adjacency[start].length === 0) continue;
    const componentRows = [];
    const componentColumns = [];
    const stack = [start];
    visited[start] = true;
    while (stack.length > 0) {
      const node = stack.pop();
      if (node < rowCount) componentRows.push(node);
      else componentColumns.push(node - rowCount);
      for (const next of adjacency[node]) {
        if (visited[next]) continue;
        visited[next] = true;
        stack.push(next);
      }
    }
    componentRows.sort((left, right) => left - right);
    componentColumns.sort((left, right) => left - right);
    if (componentRows.length === 0 || componentColumns.length === 0) continue;
    const localWeights = componentRows.map((row) => componentColumns.map((column) => weights[row][column]));
    const localAssignment = lexicographicMaximumAssignment(
      localWeights,
      componentRows.map((_, index) => index),
      componentColumns.map((_, index) => index)
    );
    for (let localRow = 0; localRow < componentRows.length; localRow += 1) {
      const localColumn = localAssignment[localRow] ?? -1;
      if (localColumn < 0) continue;
      const statementId = rows[componentRows[localRow]];
      const receiptId = columns[componentColumns[localColumn]];
      assignment.set(statementId, receiptId);
    }
  }
  return assignment;
}
function inspectReconciliationRanking(input) {
  const { reviewAssignment } = reconcile(input);
  return {
    assignments: [...reviewAssignment].sort(([left], [right]) => compareUtf8(left, right)).map(([statementTransactionId, receiptId]) => ({ statementTransactionId, receiptId }))
  };
}
function reconcile(input) {
  const receiptAmountBuckets = /* @__PURE__ */ new Map();
  for (const receipt of input.receipts) {
    const day = utcDay(receipt.purchasedDate);
    if (day === null || !safeAmount(receipt.amountYen)) continue;
    const amounts = receiptAmountBuckets.get(day) ?? /* @__PURE__ */ new Map();
    amounts.set(receipt.amountYen, (amounts.get(receipt.amountYen) ?? 0) + 1);
    receiptAmountBuckets.set(day, amounts);
  }
  const statementAmountBuckets = /* @__PURE__ */ new Map();
  for (const statement of input.statements) {
    const day = statement.kind === "purchase" ? utcDay(statement.usedDate) : null;
    if (day === null || !safeAmount(statement.amountYen)) continue;
    const amounts = statementAmountBuckets.get(day) ?? /* @__PURE__ */ new Map();
    amounts.set(statement.amountYen, (amounts.get(statement.amountYen) ?? 0) + 1);
    statementAmountBuckets.set(day, amounts);
  }
  const exactCount = (index, day, amount) => {
    let count = 0;
    for (let offset = -RECONCILIATION_RULES.candidateDateWindowDays; offset <= RECONCILIATION_RULES.candidateDateWindowDays; offset += 1) {
      count += index.get(day + offset)?.get(amount) ?? 0;
    }
    return count;
  };
  const statements = input.statements.filter((item) => !input.excludedStatementIds?.has(item.statementTransactionId)).sort((a, b) => compareUtf8(a.statementTransactionId, b.statementTransactionId));
  const receipts = input.receipts.filter((item) => !input.excludedReceiptIds?.has(item.receiptId)).sort((a, b) => compareUtf8(a.receiptId, b.receiptId));
  const receiptBuckets = /* @__PURE__ */ new Map();
  for (const receipt of receipts) {
    const day = utcDay(receipt.purchasedDate);
    if (day === null) continue;
    const bucket = receiptBuckets.get(day) ?? [];
    bucket.push(receipt);
    receiptBuckets.set(day, bucket);
  }
  const allByStatement = /* @__PURE__ */ new Map();
  const allByReceipt = /* @__PURE__ */ new Map();
  for (const statement of statements) {
    if (statement.kind !== "purchase") continue;
    const statementDay = utcDay(statement.usedDate);
    if (statementDay === null || !safeAmount(statement.amountYen)) continue;
    for (let offset = -RECONCILIATION_RULES.candidateDateWindowDays; offset <= RECONCILIATION_RULES.candidateDateWindowDays; offset += 1) {
      const dayReceipts = receiptBuckets.get(statementDay + offset);
      if (!dayReceipts) continue;
      for (const receipt of dayReceipts) {
        if (input.rejectedPairs?.has(`${statement.statementTransactionId}\0${receipt.receiptId}`)) continue;
        if (!safeAmount(receipt.amountYen)) continue;
        const receiptDay = utcDay(receipt.purchasedDate);
        if (receiptDay === null) continue;
        const dateDistanceDays = Math.abs(statementDay - receiptDay);
        const amountDeltaYen = Math.abs(statement.amountYen - receipt.amountYen);
        const amountExact = amountDeltaYen === 0;
        const statementMerchant = normalizeReconciliationMerchant(statement.merchant);
        const merchantAutoSimilarity = reconciliationMerchantSimilarity(statementMerchant, receipt.merchant);
        const merchantSimilarity = reconciliationMerchantSimilarity(normalizeCandidateMerchant(statementMerchant), normalizeCandidateMerchant(receipt.merchant));
        const aliasMatch = !!statementMerchant && !!normalizeReconciliationMerchant(receipt.merchant) && (input.aliases?.has(merchantAliasKey(statement.merchant, receipt.merchant)) ?? false);
        const allowedDelta = Math.max(RECONCILIATION_RULES.amountToleranceAbsoluteYen, statement.amountYen * RECONCILIATION_RULES.amountToleranceRatio);
        if (amountDeltaYen > allowedDelta) continue;
        const samePaymentSource = statement.preferredAccountIds?.includes(receipt.actualAccountId) ?? false;
        const uniqueExactAmountPair = amountExact && exactCount(receiptAmountBuckets, statementDay, statement.amountYen) === 1 && exactCount(statementAmountBuckets, receiptDay, receipt.amountYen) === 1;
        const autoMerchantSimilarity = samePaymentSource && statement.preferredAccountIds?.length === 1 && uniqueExactAmountPair ? 1 : merchantAutoSimilarity;
        const reasons = [];
        if (amountExact) reasons.push("amount_exact");
        else reasons.push("amount_close");
        if (dateDistanceDays <= RECONCILIATION_RULES.autoMatchDateWindowDays) reasons.push("date_close");
        else reasons.push("date_within_window");
        if (merchantSimilarity >= RECONCILIATION_RULES.candidateMerchantSimilarity) reasons.push("merchant_similar");
        if (aliasMatch) reasons.push("merchant_alias_match");
        if (samePaymentSource) reasons.push("payment_source_match");
        const candidate = {
          statementTransactionId: statement.statementTransactionId,
          receiptId: receipt.receiptId,
          rank: 0,
          ...scoreCandidate({ amountExact, amountDeltaYen, statementAmountYen: statement.amountYen, dateDistanceDays, merchantSimilarity, autoMerchantSimilarity, aliasMatch, samePaymentSource }),
          amountDeltaYen,
          dateDistanceDays,
          merchantSimilarity,
          autoMerchantSimilarity,
          directMerchantSimilarity: merchantAutoSimilarity,
          reasons,
          aliasMatch
        };
        const statementCandidates = allByStatement.get(statement.statementTransactionId) ?? [];
        statementCandidates.push(candidate);
        allByStatement.set(statement.statementTransactionId, statementCandidates);
        const receiptCandidates = allByReceipt.get(receipt.receiptId) ?? [];
        receiptCandidates.push(candidate);
        allByReceipt.set(receipt.receiptId, receiptCandidates);
      }
    }
  }
  const compareCandidates = (a, b) => b.autoScore - a.autoScore || compareUtf8(a.statementTransactionId, b.statementTransactionId) || compareUtf8(a.receiptId, b.receiptId);
  for (const list of allByStatement.values()) list.sort(compareCandidates);
  for (const list of allByReceipt.values()) list.sort(compareCandidates);
  const matchedStatements = /* @__PURE__ */ new Map();
  const matchedReceipts = /* @__PURE__ */ new Map();
  for (const statement of statements) {
    const choices = allByStatement.get(statement.statementTransactionId) ?? [];
    const top = choices[0];
    if (!top || input.manualStatementIds?.has(statement.statementTransactionId)) continue;
    const receiptChoices = allByReceipt.get(top.receiptId) ?? [];
    const receiptTop = receiptChoices[0];
    const isMutualBest = receiptTop?.statementTransactionId === statement.statementTransactionId;
    const statementHasMargin = margin(top, choices[1]) >= RECONCILIATION_RULES.autoMatchMargin;
    const receiptHasMargin = margin(receiptTop, receiptChoices[1]) >= RECONCILIATION_RULES.autoMatchMargin;
    const isExactAndStrong = top.amountDeltaYen === 0 && top.dateDistanceDays <= RECONCILIATION_RULES.autoMatchDateWindowDays && (top.autoMerchantSimilarity >= RECONCILIATION_RULES.autoMatchMerchantSimilarity || top.aliasMatch) && top.autoScore >= RECONCILIATION_RULES.autoMatchScore && (top.directMerchantSimilarity >= RECONCILIATION_RULES.autoMatchMerchantSimilarity || top.aliasMatch) && (!input.requireSamePaymentSourceForAutoMatch || statement.preferredAccountIds?.length === 1 && top.reasons.includes("payment_source_match"));
    if (isMutualBest && statementHasMargin && receiptHasMargin && isExactAndStrong) {
      matchedStatements.set(statement.statementTransactionId, top.receiptId);
      matchedReceipts.set(top.receiptId, statement.statementTransactionId);
    }
  }
  const ambiguous = (candidate) => {
    const s = allByStatement.get(candidate.statementTransactionId) ?? [];
    const r = allByReceipt.get(candidate.receiptId) ?? [];
    const st = s[0];
    const rt = r[0];
    return margin(st, s[1]) < RECONCILIATION_RULES.autoMatchMargin || margin(rt, r[1]) < RECONCILIATION_RULES.autoMatchMargin || st?.receiptId !== candidate.receiptId || rt?.statementTransactionId !== candidate.statementTransactionId;
  };
  const reviewAssignment = computeReviewAssignment(statements, allByStatement, matchedStatements, matchedReceipts, input.manualStatementIds);
  const candidates = [];
  for (const statement of statements) {
    const choices = allByStatement.get(statement.statementTransactionId) ?? [];
    const matchedReceiptId = matchedStatements.get(statement.statementTransactionId);
    const assignedReceiptId = reviewAssignment.get(statement.statementTransactionId);
    const outputCandidates = [...choices].sort((a, b) => Number(b.receiptId === matchedReceiptId) - Number(a.receiptId === matchedReceiptId) || b.score - a.score || compareCandidates(a, b)).slice(0, RECONCILIATION_RULES.candidatesPerStatement);
    if (!matchedReceiptId && assignedReceiptId) {
      const assignedIndex = outputCandidates.findIndex((candidate) => candidate.receiptId === assignedReceiptId);
      if (assignedIndex > 0 && outputCandidates[0].score - outputCandidates[assignedIndex].score <= RECONCILIATION_RULES.autoMatchMargin) {
        outputCandidates.unshift(...outputCandidates.splice(assignedIndex, 1));
      }
    }
    outputCandidates.forEach((candidate, index) => {
      candidates.push({
        statementTransactionId: candidate.statementTransactionId,
        receiptId: candidate.receiptId,
        rank: index + 1,
        score: candidate.score,
        amountDeltaYen: candidate.amountDeltaYen,
        dateDistanceDays: candidate.dateDistanceDays,
        merchantSimilarity: candidate.merchantSimilarity,
        reasons: ambiguous(candidate) ? [...candidate.reasons, "ambiguous_candidates"] : candidate.reasons
      });
    });
  }
  const statementResults = statements.map((statement) => {
    if (statement.kind === "refund") return { statementTransactionId: statement.statementTransactionId, status: "unmatched_statement", matchedReceiptId: null, reasonCodes: ["refund_not_supported"] };
    const receiptId = matchedStatements.get(statement.statementTransactionId);
    if (receiptId) return { statementTransactionId: statement.statementTransactionId, status: "matched", matchedReceiptId: receiptId, reasonCodes: ["automatic_high_confidence_match"] };
    const hasCandidate = (allByStatement.get(statement.statementTransactionId)?.length ?? 0) > 0;
    const hasAmbiguity = (allByStatement.get(statement.statementTransactionId) ?? []).some(ambiguous);
    return {
      statementTransactionId: statement.statementTransactionId,
      status: hasCandidate ? "needs_review" : "unmatched_statement",
      matchedReceiptId: null,
      reasonCodes: hasCandidate ? ["candidate_requires_review", ...hasAmbiguity ? ["ambiguous_candidates"] : []] : ["no_candidate"]
    };
  });
  const receiptResults = receipts.map((receipt) => {
    const statementTransactionId = matchedReceipts.get(receipt.receiptId);
    if (statementTransactionId) return { receiptId: receipt.receiptId, status: "matched", matchedStatementTransactionId: statementTransactionId, reasonCodes: ["automatic_high_confidence_match"] };
    const hasCandidate = (allByReceipt.get(receipt.receiptId)?.length ?? 0) > 0;
    const hasAmbiguity = (allByReceipt.get(receipt.receiptId) ?? []).some(ambiguous);
    return { receiptId: receipt.receiptId, status: hasCandidate ? "needs_review" : "unmatched_receipt", matchedStatementTransactionId: null, reasonCodes: hasCandidate ? ["candidate_requires_review", ...hasAmbiguity ? ["ambiguous_candidates"] : []] : ["no_candidate"] };
  });
  return {
    result: { ruleVersion: RECONCILIATION_RULE_VERSION, candidates, statementResults, receiptResults },
    reviewAssignment
  };
}
function runReconciliationEngine(input) {
  return reconcile(input).result;
}
export {
  RECONCILIATION_RULES,
  RECONCILIATION_RULE_VERSION,
  inspectReconciliationRanking,
  merchantAliasKey,
  normalizeReconciliationMerchant,
  reconciliationMerchantSimilarity,
  runReconciliationEngine
};
