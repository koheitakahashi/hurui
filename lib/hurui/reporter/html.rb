# frozen_string_literal: true

require "cgi"

module Hurui
  module Reporter
    # Self-contained single-file HTML report (zero external CDN dependencies)
    # with status filters, score summary, syntax-styled diffs, and optional test suggestions.
    class Html
      def initialize(config:)
        @config = config
      end

      def render(report)
        return render_baseline_failure(report) if report.baseline_failed

        pct = format("%.2f%%", report.score * 100.0)
        passed = report.passed?(min_score: @config.min_score)
        badge_class = passed ? "badge-pass" : "badge-fail"
        badge_text = passed ? "PASS" : "FAIL"
        actionable_count = report.total - report.killed
        banner_html = if report.fail_fast_triggered?
                        %(<section class="banner banner-warn">Stopped early: <code>--fail-fast</code> threshold (#{@config.fail_fast}) reached.</section>)
                      else
                        ""
                      end

        cards_html = report.results.map { |res| render_card(res, report) }.join("\n")

        <<~HTML
          <!DOCTYPE html>
          <html lang="en">
          <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <title>Hurui Mutation Report — #{pct}</title>
            <style>
              :root {
                --bg: #0f172a; --card: #1e293b; --border: #334155; --text: #e2e8f0; --muted: #94a3b8;
                --green: #22c55e; --red: #ef4444; --amber: #f59e0b; --blue: #38bdf8; --purple: #a855f7;
              }
              * { box-sizing: border-box; }
              body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; background: var(--bg); color: var(--text); line-height: 1.5; }
              .container { max-width: 1120px; margin: 0 auto; padding: 28px 20px 64px; }
              header { display: flex; align-items: center; justify-content: space-between; flex-wrap: wrap; gap: 16px; margin-bottom: 24px; }
              h1 { margin: 0; font-size: 1.5rem; letter-spacing: -0.02em; }
              .badge { padding: 4px 12px; border-radius: 999px; font-weight: 700; font-size: 0.85rem; }
              .badge-pass { background: rgba(34,197,94,.18); color: var(--green); border: 1px solid var(--green); }
              .badge-fail { background: rgba(239,68,68,.18); color: var(--red); border: 1px solid var(--red); }
              .banner { padding: 14px 16px; border-radius: 10px; margin-bottom: 18px; border: 1px solid var(--border); }
              .banner-error { background: rgba(239,68,68,.14); border-color: var(--red); }
              .banner-warn { background: rgba(245,158,11,.14); border-color: var(--amber); color: var(--amber); }
              .stats { display: grid; grid-template-columns: repeat(auto-fit, minmax(140px, 1fr)); gap: 12px; margin-bottom: 24px; }
              .stat { background: var(--card); border: 1px solid var(--border); border-radius: 10px; padding: 14px 16px; }
              .stat-label { font-size: 0.78rem; color: var(--muted); text-transform: uppercase; letter-spacing: 0.04em; }
              .stat-val { font-size: 1.4rem; font-weight: 700; margin-top: 4px; }
              .controls { display: flex; flex-wrap: wrap; gap: 8px; margin-bottom: 18px; align-items: center; }
              .btn { background: var(--card); color: var(--text); border: 1px solid var(--border); border-radius: 8px; padding: 6px 12px; cursor: pointer; font-size: 0.85rem; }
              .btn.active { border-color: var(--blue); color: var(--blue); background: rgba(56,189,248,.12); }
              .search { margin-left: auto; background: var(--card); color: var(--text); border: 1px solid var(--border); border-radius: 8px; padding: 6px 12px; min-width: 240px; }
              .card { background: var(--card); border: 1px solid var(--border); border-radius: 10px; padding: 14px 16px; margin-bottom: 12px; }
              .card-head { display: flex; align-items: center; gap: 10px; flex-wrap: wrap; }
              .pill { font-size: 0.72rem; font-weight: 700; padding: 2px 8px; border-radius: 6px; text-transform: uppercase; }
              .pill-survived { background: rgba(239,68,68,.2); color: var(--red); }
              .pill-uncovered { background: rgba(245,158,11,.2); color: var(--amber); }
              .pill-killed { background: rgba(34,197,94,.2); color: var(--green); }
              .pill-timeout, .pill-error, .pill-unresolved { background: rgba(168,85,247,.2); color: var(--purple); }
              .subj { font-weight: 600; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
              .loc { color: var(--muted); font-size: 0.85rem; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
              .op { margin-left: auto; color: var(--muted); font-size: 0.8rem; }
              pre.diff { margin: 10px 0 0; padding: 10px 12px; background: #0b1120; border-radius: 8px; overflow-x: auto; font-size: 0.84rem; }
              .diff-del { color: #fca5a5; }
              .diff-add { color: #86efac; }
              .meta { margin-top: 8px; color: var(--muted); font-size: 0.82rem; }
              pre.suggestion { margin: 8px 0 0; padding: 10px 12px; background: #111827; border-left: 3px solid var(--blue); border-radius: 6px; font-size: 0.82rem; overflow-x: auto; }
            </style>
          </head>
          <body>
            <div class="container">
              <header>
                <div>
                  <h1>Hurui Mutation Report</h1>
                  <div class="loc">Hurui v#{CGI.escapeHTML(Hurui::VERSION)} &middot; #{format("%.3fs", report.duration)} (#{format("%.0f", report.mutations_per_second)} mut/s)</div>
                </div>
                <span class="badge #{badge_class}">#{badge_text} &middot; #{pct}</span>
              </header>
              #{banner_html}
              <section class="stats">
                <div class="stat"><div class="stat-label">Score</div><div class="stat-val">#{pct}</div></div>
                <div class="stat"><div class="stat-label">Total</div><div class="stat-val">#{report.total}</div></div>
                <div class="stat"><div class="stat-label">Killed</div><div class="stat-val" style="color:var(--green)">#{report.killed}</div></div>
                <div class="stat"><div class="stat-label">Survived</div><div class="stat-val" style="color:var(--red)">#{report.survived}</div></div>
                <div class="stat"><div class="stat-label">Uncovered</div><div class="stat-val" style="color:var(--amber)">#{report.uncovered}</div></div>
                <div class="stat"><div class="stat-label">Timeout / Err</div><div class="stat-val" style="color:var(--purple)">#{report.timeouts + report.errors + report.unresolved}</div></div>
              </section>

              <div class="controls">
                <button class="btn active" data-filter="actionable">Actionable (#{actionable_count})</button>
                <button class="btn" data-filter="survived">Survived (#{report.survived})</button>
                <button class="btn" data-filter="uncovered">Uncovered (#{report.uncovered})</button>
                <button class="btn" data-filter="killed">Killed (#{report.killed})</button>
                <button class="btn" data-filter="all">All (#{report.total})</button>
                <input class="search" type="search" placeholder="Filter by file, subject, operator...">
              </div>

              <main id="cards">
                #{cards_html}
              </main>
            </div>

            <script>
              const buttons = document.querySelectorAll('.btn[data-filter]');
              const cards = document.querySelectorAll('.card');
              const search = document.querySelector('.search');
              let activeFilter = 'actionable';

              function applyFilters() {
                const q = search.value.trim().toLowerCase();
                cards.forEach(c => {
                  const st = c.dataset.status;
                  const matchStatus =
                    activeFilter === 'all' ||
                    (activeFilter === 'actionable' ? st !== 'killed' : st === activeFilter);
                  const matchQuery = !q || c.dataset.search.includes(q);
                  c.style.display = (matchStatus && matchQuery) ? '' : 'none';
                });
              }

              buttons.forEach(btn => {
                btn.addEventListener('click', () => {
                  buttons.forEach(b => b.classList.remove('active'));
                  btn.classList.add('active');
                  activeFilter = btn.dataset.filter;
                  applyFilters();
                });
              });
              search.addEventListener('input', applyFilters);
              applyFilters();
            </script>
          </body>
          </html>
        HTML
      end

      private

      def render_baseline_failure(report)
        err = CGI.escapeHTML(report.baseline_error.to_s)
        <<~HTML
          <!DOCTYPE html>
          <html lang="en">
          <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <title>Hurui Mutation Report — BASELINE FAILED</title>
            <style>
              body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; background: #0f172a; color: #e2e8f0; line-height: 1.5; }
              .container { max-width: 1120px; margin: 0 auto; padding: 28px 20px 64px; }
              header { display: flex; align-items: center; justify-content: space-between; margin-bottom: 24px; }
              .badge-fail { padding: 4px 12px; border-radius: 999px; font-weight: 700; font-size: 0.85rem; background: rgba(239,68,68,.18); color: #ef4444; border: 1px solid #ef4444; }
              .banner-error { padding: 14px 16px; border-radius: 10px; background: rgba(239,68,68,.14); border: 1px solid #ef4444; }
              pre.diff { margin: 10px 0 0; padding: 10px 12px; background: #0b1120; border-radius: 8px; overflow-x: auto; font-size: 0.84rem; }
              .meta { margin-top: 8px; color: #94a3b8; font-size: 0.82rem; }
            </style>
          </head>
          <body>
            <div class="container">
              <header>
                <h1>Hurui Mutation Report</h1>
                <span class="badge-fail">BASELINE FAILED</span>
              </header>
              <section class="banner-error">
                <strong>Baseline test suite failed before mutation testing could start.</strong>
                <pre class="diff">#{err}</pre>
                <div class="meta">Fix failing specs before running mutation testing (or pass <code>--no-baseline</code>).</div>
              </section>
            </div>
          </body>
          </html>
        HTML
      end

      def render_card(res, report)
        mutation = res.mutation
        idx = report.source_indices[mutation.file_path]
        diff_html = if idx
                      mutation.diff(idx).each_line(chomp: true).map do |line|
                        escaped = CGI.escapeHTML(line)
                        if line.start_with?("- ")
                          "<span class=\"diff-del\">#{escaped}</span>"
                        elsif line.start_with?("+ ")
                          "<span class=\"diff-add\">#{escaped}</span>"
                        else
                          escaped
                        end
                      end.join("\n")
                    else
                      ""
                    end

        meta_parts = []
        meta_parts << "Killed by: #{CGI.escapeHTML(res.killing_test)}" if res.killing_test
        meta_parts << "Implied by probe ##{res.implied_by}" if res.implied_by
        meta_parts << "Error: #{CGI.escapeHTML(res.error_message)}" if res.error_message
        meta_parts << format("%.3fs", res.duration) if res.duration.positive?
        meta_html = meta_parts.empty? ? "" : "<div class=\"meta\">#{meta_parts.join(" &middot; ")}</div>"

        suggestion_html = if @config.suggest_tests? && (res.survived? || res.uncovered?)
                            "<pre class=\"suggestion\">#{CGI.escapeHTML(Suggestion.for(mutation))}</pre>"
                          else
                            ""
                          end

        search_key = CGI.escapeHTML("#{mutation.file_path} #{mutation.subject_name} #{mutation.operator} #{res.status}".downcase)

        <<~CARD
          <article class="card" data-status="#{res.status}" data-search="#{search_key}">
            <div class="card-head">
              <span class="pill pill-#{res.status}">#{res.status}</span>
              <span class="subj">#{CGI.escapeHTML(mutation.subject_name)}</span>
              <span class="loc">#{CGI.escapeHTML(mutation.location)}</span>
              <span class="op">#{CGI.escapeHTML(mutation.operator.to_s)}</span>
            </div>
            <pre class="diff">#{diff_html}</pre>
            #{meta_html}
            #{suggestion_html}
          </article>
        CARD
      end
    end
  end
end
