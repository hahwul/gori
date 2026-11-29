/* The 0.10.0 release film, as data. Copy this file for the next release and rewrite every line of it:
   the words, the frame names and the cell positions all belong to the captures they were written for.

   Times inside `footage` are seconds from the moment that chapter's screen has resolved.
   `null` as an end time means "until the footage ends". Positions are terminal cells
   (column, row), counted from the capture's top-left; row 0 is the blank line tmux leaves
   above the TUI, so the tab bar is row 3. `frames.py --rows` prints them.

   frames   [time, name, height?]      name is the .svg in the frames dir; height 442 = 96x24, 658 = 96x36
   cam      [time, seconds, cx, cy, k] move the camera so (cx, cy) in capture units is centred at zoom k
   hl       [col, row, cols, rows, in, out, wipe?]   a gold box over those cells
   keys     { from, to, items: [{ key, at: [..] } | { type, at: [..] }] }   key caps, bottom right
   caps     [text, in, out]            one caption at a time, bottom left; ASCII plus Latin-1 only
   where    [text, in, out]            the label above the screen; null in = when the screen appears */
const typing = (prefix, n, t0, step) => Array.from({ length: n }, (_, i) => [t0 + i * step, `${prefix}${String(i).padStart(2, '0')}`]);
const at = (t0, n, step) => Array.from({ length: n }, (_, i) => t0 + i * step);

window.STORYBOARD = {
  title: { rail: '0.10.0', word: 'gori', label: 'release 0.10.0' },
  thesis: { k: "what's new in 0.10.0", lines: ['More ways', 'into the <em>loop.</em>'] },

  chapters: [
    { rail: 'LLM targets', k: 'llm targets', lines: ['Point it at', 'an AI <em>target.</em>'], field: 'loop', len: 10.4,
      footage: {
        h: 442,
        where: [['history / llm', null, 3.5], ['probe / findings', 3.5, 6.3], ['history / mcp', 6.3, null]],
        // typing 'llm:' alone flashes an "invalid filter" note for one frame; that frame is left out
        frames: [[0, 'l-all'], [0.35, 'l-filter-open'], ...typing('l-type-', 8, 0.95, 0.105).filter(f => f[1] !== 'l-type-03'),
                 [2.1, 'l-filtered'], [3.55, 'p-list'], [4.75, 'p-detail'], [6.35, 'p-flow'], [6.75, 'p-flow-resp'], [7.1, 'p-mcp']],
        cam: [[0, 1, 437, 221, 1], [0.35, 0.75, 273, 138, 1.6], [2.1, 0.7, 336, 170, 1.3], [3.55, 0.6, 437, 221, 1], [4.75, 0.7, 437, 200, 1.12],
              [6.35, 0.6, 437, 221, 1], [7.1, 0.8, 301.5, 262, 1.45], [8.1, 1.8, 572.5, 262, 1.45]],
        hl: [[4, 8, 87, 4, 2.75, 3.5], [3, 15, 88, 1, 4.1, 4.75], [4, 9, 45, 2, 5.4, 6.35], [6, 16, 86, 2, 8.0, null, 1.9]],
        keys: [{ from: 0.15, to: 3.3, items: [{ key: '/', at: [0.3] }, { type: 'llm:true', at: at(0.95, 8, 0.105) }, { key: 'ENTER', at: [2.05] }] },
               { from: 3.35, to: 7.7, items: [{ key: '7', at: [3.5] }, { key: 'ENTER', at: [4.7, 6.3] }, { key: 'RIGHT', at: [6.7, 7.05] }] }],
        caps: [['llm:true finds LLM API calls on any host', 0.4, 2.0], ['16 flows -> 4 LLM calls', 2.15, 3.45],
               ['Probe flags a reply written to steer an agent', 3.6, 6.25], ['An MCP tool description that hides from the user', 6.4, null]],
      } },

    { rail: 'MCP', k: 'mcp', lines: ['Choose what', 'the agent <em>gets.</em>'], field: 'seam', len: 10.7,
      footage: {
        h: 658,
        where: [['preferences / ai / mcp features', null, 6.3], ['fuzzer', 6.3, null]],
        frames: [[0, 'm-00'], [0.9, 'm-01'], [1.25, 'm-02'], [1.6, 'm-03'], [1.85, 'm-04'], [2.1, 'm-05'], [2.45, 'm-06'], [2.8, 'm-07'], [3.05, 'm-08'],
                 [3.4, 'm-09'], [3.65, 'm-10'], [5.0, 'm-11'], [6.3, 'f-00'], [8.3, 'f-01'], [8.65, 'f-02']],
        cam: [[0, 1, 437, 400, 1], [0.2, 0.8, 419, 430, 1.22], [6.3, 0.7, 437, 235, 1], [8.65, 0.7, 437, 400, 1.12]],
        hl: [[7, 21, 23, 1, 4.0, 5.0], [7, 24, 23, 3, 4.1, 5.0], [5, 30, 16, 1, 5.5, 6.3],
             [6, 4, 16, 1, 6.95, 8.6], [48, 11, 43, 1, 7.15, 8.6], [48, 18, 25, 1, 7.35, 8.6], [3, 25, 60, 1, 9.4, null]],
        keys: [{ from: 0.75, to: 6.2, items: [{ key: 'DOWN', at: [0.9, 1.6, 1.85, 2.1, 2.8, 3.4] }, { key: 'SPACE', at: [1.25, 2.45, 3.05, 3.65] }, { key: 'ENTER', at: [5.0] }] },
               { from: 8.45, to: null, items: [{ key: 'CTRL+R', at: [8.6] }] }],
        caps: [['One checkbox per workbench tab', 0.3, 3.9], ['Off hides those tools from the agent, and refuses them', 4.0, 6.2],
               ['An agent prepared this Fuzzer tab over MCP · nothing sent', 6.4, 8.5], ['You press run · 6 sent, one answers 200', 8.7, null]],
      } },

    { rail: 'Source maps', k: 'source maps', lines: ['Find what', 'the bundle <em>hides.</em>'], field: 'rings', len: 9.9,
      footage: {
        h: 442,   // the History half is 96x24; the Sitemap half names its own height
        where: [['history', null, 5.5], ['target / sitemap', 5.5, null]],
        frames: [[0, 'sh-all'], [0.3, 'sh-filter-open'], ...typing('sh-ftype-', 8, 0.7, 0.1).filter(f => f[1] !== 'sh-ftype-04'), [1.75, 'sh-list'], [2.3, 'sh-pal-open'],
                 ...typing('sh-ptype-', 6, 2.7, 0.11), [3.7, 'sh-toast'],
                 [5.5, 's-map-before', 658], [6.15, 's-space', 658], [6.5, 's-display', 658], [6.85, 's-display-on', 658], [7.4, 's-map-after', 658]],
        cam: [[0, 1, 437, 221, 1], [0.3, 0.7, 273, 138, 1.6], [1.75, 0.6, 336, 170, 1.3], [2.3, 0.6, 437, 200, 1.2], [3.7, 0.7, 437, 221, 1],
              [5.5, 0.01, 437, 300, 1.05], [7.4, 0.7, 437, 380, 1.05]],
        hl: [[3, 8, 89, 1, 1.85, 2.3], [21, 9, 20, 1, 3.35, 3.7], [8, 22, 56, 1, 4.4, 5.5], [36, 20, 24, 1, 6.95, 7.4], [5, 18, 86, 11, 8.0, null, 0.7]],
        keys: [{ from: 0.15, to: 2.2, items: [{ key: '/', at: [0.3] }, { type: 'path:.js', at: at(0.7, 8, 0.1) }, { key: 'ENTER', at: [1.7] }] },
               { from: 2.2, to: 5.4, items: [{ key: 'CTRL+P', at: [2.25] }, { type: 'unpack', at: at(2.7, 6, 0.11) }, { key: 'ENTER', at: [3.65] }] },
               { from: 6.0, to: 7.9, items: [{ key: 'SPACE', at: [6.1] }, { key: 'Z', at: [6.45] }, { key: 'J', at: [6.8] }] }],
        caps: [['A minified bundle in History', 0.4, 2.2], ['Unpack source map fetches the .map it points at', 2.35, 3.6], ['8 endpoints recovered from the original sources', 3.75, 5.4],
               ['Sitemap > Display > JS references', 5.55, 7.3], ['Paths the bundle knows and no request has reached', 7.45, null]],
      } },
  ],

  also: { rail: 'Also', k: 'also in 0.10.0', rows: [
    ['Request smuggling', 'CL.0, H2.CL, H2.TE and 0.CL probes'],
    ['GraphQL import', 'one request template per query and mutation'],
    ['Repeater', 'convert body, change method, follow redirects'],
    ['Param Miner', 'every probe carries a cache-buster'],
    ['JWT crack', 'HS256, HS384 and HS512 secrets, offline'],
  ] },

  end: { rail: 'Begin', k: 'gori 0.10.0', lines: ['Sit in the <em>loop.</em>'], install: 'curl -fsSL https://gori.hahwul.com/install.sh | bash', site: 'gori.hahwul.com' },
};
