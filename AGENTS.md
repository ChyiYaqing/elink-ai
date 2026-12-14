# AGENTS.md

Remember, answer the questions in Chinese.

## PR 审查与合并

- 每个 PR 使用 GPT-6.3-Astra（`gpt-6.3-astra`，`xhigh`）独立审查，最多三轮。无需请求或等待 Gemini。
- 发现问题时先核实、修复并验证，再对更新后的提交复审。三轮后仍未达成一致，停止合并并向用户说明分歧。
- 确认最新提交已通过审查、所有 CI 检查通过并满足仓库审批要求后，直接合并，无需另行确认。不得绕过检查或强制合并。

## 修复流程

- 修复缺陷前先创建或关联 GitHub Issue，明确问题与验收标准。
- 从最新的 `main` 创建关联 Issue 的修复分支，不直接向 `main` 提交或推送修复。
- 通过 Pull Request 提交修复，PR 正文使用 `Closes #<issue>` 关联 Issue，并说明修改及验证结果。
- 合并后确认 PR 已合并、Issue 已关闭，再报告修复完成。

Behavioral guidelines to reduce common LLM coding mistakes. Merge with project-specific instructions as needed.

**Tradeoff:** These guidelines bias toward caution over speed. For trivial tasks, use judgment.

## 1. Think Before Coding

**Don't assume. Don't hide confusion. Surface tradeoffs.**

Before implementing:

- State your assumptions explicitly. If uncertain, ask.
- If multiple interpretations exist, present them - don't pick silently.
- If a simpler approach exists, say so. Push back when warranted.
- If something is unclear, stop. Name what's confusing. Ask.

## 2. Simplicity First

**Minimum code that solves the problem. Nothing speculative.**

- No features beyond what was asked.
- No abstractions for single-use code.
- No "flexibility" or "configurability" that wasn't requested.
- No error handling for impossible scenarios.
- If you write 200 lines and it could be 50, rewrite it.

Ask yourself: "Would a senior engineer say this is overcomplicated?" If yes, simplify.

## 3. Surgical Changes

**Touch only what you must. Clean up only your own mess.**

When editing existing code:

- Don't "improve" adjacent code, comments, or formatting.
- Don't refactor things that aren't broken.
- Match existing style, even if you'd do it differently.
- If you notice unrelated dead code, mention it - don't delete it.

When your changes create orphans:

- Remove imports/variables/functions that YOUR changes made unused.
- Don't remove pre-existing dead code unless asked.

The test: Every changed line should trace directly to the user's request.

## 4. Goal-Driven Execution

**Define success criteria. Loop until verified.**

Transform tasks into verifiable goals:

- "Add validation" → "Write tests for invalid inputs, then make them pass"
- "Fix the bug" → "Write a test that reproduces it, then make it pass"
- "Refactor X" → "Ensure tests pass before and after"

For multi-step tasks, state a brief plan:

```
1. [Step] → verify: [check]
2. [Step] → verify: [check]
3. [Step] → verify: [check]
```

Strong success criteria let you loop independently. Weak criteria ("make it work") require constant clarification.

---

**These guidelines are working if:** fewer unnecessary changes in diffs, fewer rewrites due to overcomplication, and clarifying questions come before implementation rather than after mistakes.
