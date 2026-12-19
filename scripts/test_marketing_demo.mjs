import assert from 'node:assert/strict'
import { existsSync, readdirSync, readFileSync } from 'node:fs'
import test from 'node:test'
import { mountWorkflow } from '../marketing-page/workflow.mjs'

function marketingPage(filename) {
  return readFileSync(new URL(`../marketing-page/${filename}`, import.meta.url), 'utf8')
}

const page = marketingPage('index.html')

function block(pattern, source = page) {
  const match = source.match(pattern)
  assert.ok(match, `the page has no block matching ${pattern}`)
  return match[0]
}

test('the marketing page omits the retired beta access request form and script', () => {
  assert.equal(existsSync(new URL('../marketing-page/beta-request.mjs', import.meta.url)), false)
  assert.doesNotMatch(page, /beta-request|Request beta access/i)
  assert.doesNotMatch(marketingPage('styles.css'), /\.beta-request\b/)
  assert.doesNotMatch(marketingPage('help.html'), /#beta-request|request beta access/i)
  assert.doesNotMatch(marketingPage('privacy.html'), /Beta access requests/i)
})

test('Codex and Grok use vector marks across every placement without changing badge sizes', () => {
  const codexMarks = [...page.matchAll(/<span class="provider-mark codex"[^>]*>([\s\S]*?)<\/span>/g)]
  const grokMarks = [...page.matchAll(/<span class="provider-mark grok"[^>]*>([\s\S]*?)<\/span>/g)]
  const claudeMarks = [...page.matchAll(/<span class="provider-mark claude"[^>]*>([\s\S]*?)<\/span>/g)]
  const geminiMarks = [...page.matchAll(/<span class="provider-mark gemini"[^>]*>([\s\S]*?)<\/span>/g)]

  assert.equal(codexMarks.length, 4)
  assert.equal(grokMarks.length, 2)
  assert.equal(claudeMarks.length, 4)
  assert.equal(geminiMarks.length, 2)

  for (const [, content] of codexMarks) {
    assert.match(content, /^<svg\b[^>]*viewBox="0 0 24 24"[\s\S]*<\/svg>$/)
    assert.doesNotMatch(content, /›_/)
  }
  for (const [, content] of grokMarks) {
    assert.match(content, /^<svg\b[^>]*viewBox="0 0 24 24"[\s\S]*<\/svg>$/)
    assert.doesNotMatch(content, /╱/)
  }
  for (const [, content] of claudeMarks) assert.equal(content, '✳')
  for (const [, content] of geminiMarks) assert.equal(content, '✦')

  const styles = marketingPage('styles.css')
  const handoffCss = marketingPage('handoff.css')
  assert.match(styles, /\.provider-mark\s*\{[^}]*width:\s*1\.75rem;\s*height:\s*1\.75rem;/)
  assert.match(styles, /\.feature-handoff \.provider-mark\s*\{\s*width:\s*2\.2rem;\s*height:\s*2\.2rem;/)
  assert.match(styles, /\.feature-handoff \.provider-mark\s*\{\s*width:\s*1\.42rem;\s*height:\s*1\.42rem;/)
  assert.match(handoffCss, /\.handoff-provider \.provider-mark\s*\{[^}]*width:\s*1\.17rem;\s*height:\s*1\.17rem;/)
})

test('the homepage footer separates its header row and notices to prevent overlap', () => {
  const footer = block(/<footer class="site-footer">[\s\S]*?<\/footer>/)
  assert.match(footer, /class="page-width footer-inner footer-stacked"/)
  assert.match(footer, /<div class="footer-top">[\s\S]*<a class="wordmark"[\s\S]*<nav class="footer-links"[\s\S]*<\/div>/)
  assert.match(footer, /<div class="footer-notes">[\s\S]*<p>[\s\S]*<\/p>[\s\S]*<p>[\s\S]*<\/p>[\s\S]*<\/div>/)
  const styles = marketingPage('styles.css')
  assert.match(styles, /\.footer-inner \.wordmark\s*\{\s*flex-shrink:\s*0;\s*\}/)
  assert.match(styles, /\.footer-stacked\s*\{[^}]*flex-direction:\s*column;/)
})

test('the Handoff section appears before the Imaginarium', () => {
  const demoSections = [...page.matchAll(/<section\b[^>]*\sid="(handoffs|imaginarium)"/g)]
    .map(([, id]) => id)
  assert.deepEqual(demoSections, ['handoffs', 'imaginarium'])
})

test('the Handoff section says how far handoff is proven and labels its diagram', () => {
  const section = block(/<section\b[^>]*\sid="handoffs"[\s\S]*?<\/section>/)
  assert.match(section, /href="https:\/\/github\.com\/yuric\/leverage\/blob\/main\/docs\/IMPLEMENTATION\.md#what-the-handoff-milestone-proves-and-how-far"/)
  assert.match(section, /stand-in tools/)
  assert.match(block(/<div class="handoff-header">[\s\S]*?<\/button>/), /class="demo-label">Illustration</)
})

test('the footer says Leverage is not affiliated with any provider the page names', () => {
  const footer = block(/<footer class="site-footer">[\s\S]*?<\/footer>/)
  assert.match(footer, /not affiliated with or endorsed by/)
  const providers = [...block(/<ul aria-label="Example agent providers">[\s\S]*?<\/ul>/)
    .matchAll(/<\/span>\s*([^<]+?)\s*<\/li>/g)].map(([, name]) => name)
  assert.ok(providers.length > 0)
  providers.forEach((name) => assert.match(footer, new RegExp(`\\b${name}\\b`)))
})

for (const filename of ['index.html', 'help.html']) {
  test(`${filename} links to Privacy and Terms in its footer`, () => {
    const footer = block(/<footer\b[^>]*>[\s\S]*?<\/footer>/, marketingPage(filename))
    assert.match(footer, /<a\s+href="(?:\.\/)?privacy\.html"[^>]*>\s*Privacy/)
    assert.match(footer, /<a\s+href="(?:\.\/)?terms\.html"[^>]*>\s*Terms/)
  })
}

test('Help offers an email route for support in its Contact section', () => {
  const contact = block(/<section\b[^>]*\bid="contact"[^>]*>[\s\S]*?<\/section>/, marketingPage('help.html'))
  assert.match(contact, />\s*Contact\s*<\/h[2-6]>/)
  const contactText = contact.replace(/<!--[\s\S]*?-->|<[^>]*>/g, ' ')
  assert.match(contactText, /\b[\w.+-]+@[\w.-]+\.[a-z]{2,}\b/i)
})

// FR-186 (HA-27): the abuse address is published on the marketing page and
// in the terms.
test('index.html and terms.html publish the abuse address', () => {
  for (const filename of ['index.html', 'terms.html']) {
    const visible = marketingPage(filename).replace(/<!--[\s\S]*?-->/g, '')
    assert.match(visible, /To report abuse[^<]*write to\s+(?:<[^>]+>)?info@ageoflever\.com/i, filename)
  }
})

// No page under marketing-page/ may show a bracketed owner placeholder, that
// is "[... to be filled by the owner]". The owner approved the Terms and
// Privacy text and set the effective date, so none is allowed anywhere.
const publishedPages = readdirSync(new URL('../marketing-page/', import.meta.url)).filter((name) => name.endsWith('.html'))

for (const filename of publishedPages) {
  test(`${filename} shows no owner placeholder`, () => {
    const visible = marketingPage(filename).replace(/<!--[\s\S]*?-->/g, '')
    assert.deepEqual(visible.match(/\[[^\]]*to be filled by the owner[^\]]*\]/gi) ?? [], [])
  })
}

for (const filename of ['terms.html', 'privacy.html']) {
  test(`${filename} shows the effective date and no approval banner`, () => {
    const visible = marketingPage(filename).replace(/<!--[\s\S]*?-->/g, '')
    assert.match(visible, /Effective date: 2 December 2026/)
    assert.doesNotMatch(visible, /awaiting legal approval/i)
  })
}

for (const [filename, heading] of [['privacy.html', /Privacy/], ['terms.html', /Terms/]]) {
  test(`${filename} is a standalone page with the shared Help stylesheet`, () => {
    const source = marketingPage(filename)
    assert.match(source, /<link\b[^>]*\bhref="(?:\.\/)?help\.css"/)
    assert.match(block(/<h1\b[^>]*>[\s\S]*?<\/h1>/, source), heading)
  })
}

test('privacy.html explains Mac usage recording defaults, controls and exclusions', () => {
  const page = marketingPage('privacy.html')
  assert.match(page, /when you’re signed in to a hosted Leverage account[\s\S]*?on by default for each account on each Mac/i)
  assert.match(page, /Pointer movement also starts on by default and has its own switch in Settings/)
  assert.match(page, /toolbar shows when recording is on and lets you stop/)
  assert.match(page, /If you previously turned off sharing or pointer movement, Leverage respects that choice/)
  assert.match(page, /Earlier builds that required you to opt in still require you to opt in/)
  assert.match(page, /whether saving a task succeeded and sampled pointer positions/)
  assert.match(page, /time in each eligible tab while Leverage is active and its window is focused/)
  assert.match(page, /checkpoints and when you switch tabs/)
  assert.match(page, /Recording pauses on Credentials and Subscription, during sign-in code entry, and while an attached sheet is open/)
  assert.match(page, /while an attached sheet is open, and no pictures are taken there/)
  assert.match(page, /never record activity outside Leverage, other apps or windows, video, typed keys, credentials or payment details/)
  assert.match(page, /Turning sharing off discards unsent events and pictures and stops new uploads/)
})

test('privacy.html explains where Mac usage records go and when they are deleted', () => {
  const page = marketingPage('privacy.html')
  assert.match(page, /newer builds send these records to the hosted MacInteractionKit service/i)
  assert.match(page, /without your Leverage account ID or account token/)
  assert.match(page, /Pictures can show workspace data that appears in the window/)
  assert.match(page, /automatically removes recordings and their pictures after 14 days/)
  assert.match(page, /deleting your Leverage account leaves those recordings on their own retention schedule/i)
  assert.match(page, /for older builds that sent records to the Leverage account service, that service removes records after 14 days or when you delete your account/i)
})

test('privacy.html explains which parts of the interface a Mac usage replay shows', () => {
  const page = marketingPage('privacy.html')
  assert.match(page, /types, sizes and positions of visible controls/)
  assert.match(page, /a picture of the main window shortly after each click and tab change/)
  assert.match(page, /can show your email address, tasks, chats, project names and other text in the window/)
  assert.match(page, /Replay shows clicks and pointer paths over those pictures, or over the control shapes when a picture is missing/)
  assert.match(page, /Controls without a fixed identifier appear as unnamed shapes/)
})

test('privacy.html is accurate about Hosted apps', () => {
  const visible = marketingPage('privacy.html').replace(/<!--[\s\S]*?-->/g, '').replace(/<[^>]+>/g, '')
  assert.doesNotMatch(visible, /workspace files, and AI-provider credentials out of the hosted/)
  assert.match(visible, /hosting service receives the app’s files/)
  assert.match(visible, /Leverage admins can open any app, private ones included, and every such open is recorded/)
  assert.match(visible, /us-east-1/)
  assert.match(visible, /After an app is taken down, and after your Leverage account is deleted, the hosting service keeps its records of each app, its deploys and its name/)
  assert.match(visible, /account, workspace and task IDs/)
})

const fields = ['title', 'brief', 'check', 'delivery']

function fixture() {
  const ownerDocument = { activeElement: null }

  function element() {
    const control = new EventTarget()
    control.dataset = {}
    control.click = () => {
      control.focus()
      control.dispatchEvent(new Event('click'))
    }
    control.focus = () => { ownerDocument.activeElement = control }
    control.hidden = false
    return control
  }

  const panels = Array.from({ length: 5 }, element)
  const headings = panels.map((panel) => {
    const heading = element()
    panel.querySelector = (selector) => {
      assert.equal(selector, '[data-demo-heading]')
      return heading
    }
    return heading
  })
  const cards = ['Calendar', 'Inventory'].map((example) => {
    const button = element()
    fields.forEach((field) => { button.dataset[field] = `${example} ${field}` })
    return button
  })
  const reset = element()
  const outside = element()
  const status = element()
  const examples = Object.fromEntries(fields.map((field) => [field, [element(), element()]]))
  const children = [[headings[0], ...cards], [headings[1]], [headings[2]], [headings[3]], [headings[4], reset]]
  panels.forEach((panel, index) => {
    panel.contains = (node) => children[index].includes(node)
  })
  const selectors = new Map([
    ...panels.map((panel, index) => [`[data-demo-panel="${index}"]`, panel]),
    ['[data-demo-try]', cards[0]],
    ['[data-demo-reset]', reset],
    ['[data-demo-status]', status],
  ])
  const root = {
    ownerDocument,
    dataset: {},
    querySelector: (selector) => selectors.get(selector),
    querySelectorAll(selector) {
      if (selector === '[data-demo-try]') return cards
      const [, field] = selector.match(/^\[data-example="(\w+)"\]$/)
      return examples[field]
    },
  }
  const timers = new Map()
  let nextTimer = 0
  const scheduler = {
    setTimeout(callback, delay) {
      assert.ok(delay > 0)
      timers.set(++nextTimer, callback)
      return nextTimer
    },
  }
  function advance() {
    assert.equal(timers.size, 1)
    const [handle, callback] = timers.entries().next().value
    timers.delete(handle)
    callback()
  }
  function assertStage(stage, announcement) {
    assert.equal(root.dataset.stage, String(stage))
    assert.deepEqual(panels.map((panel) => panel.hidden), panels.map((_, index) => index !== stage))
    if (announcement) assert.equal(status.textContent, announcement)
  }
  function assertExample(card) {
    fields.forEach((field) => {
      examples[field].forEach((node) => assert.equal(node.textContent, card.dataset[field]))
    })
  }

  mountWorkflow(root, scheduler)
  return { root, ownerDocument, headings, cards, reset, outside, timers, advance, assertStage, assertExample }
}

const playback = ['Ready', 'Building', 'In review', 'Done']

test('one Try click fills the selected example and automatically plays through all four stages', () => {
  const demo = fixture()
  assert.equal(demo.root.dataset.enhanced, '')
  demo.assertStage(0)

  const card = demo.cards[1]
  card.click()
  playback.forEach((announcement, index) => {
    if (index > 0) demo.advance()
    demo.assertStage(index + 1, announcement)
    demo.assertExample(card)
    assert.equal(demo.ownerDocument.activeElement, demo.headings[index + 1])
  })
  assert.equal(demo.timers.size, 0)

  demo.reset.click()
  demo.assertStage(0, 'Gallery')
  assert.equal(demo.ownerDocument.activeElement, card)

  const otherCard = demo.cards[0]
  otherCard.click()
  playback.forEach((announcement, index) => {
    if (index > 0) demo.advance()
    demo.assertStage(index + 1, announcement)
    demo.assertExample(otherCard)
  })
  assert.equal(demo.timers.size, 0)
})

test('timed transitions announce stages without stealing external focus', () => {
  const demo = fixture()
  demo.cards[0].click()
  demo.outside.focus()

  playback.slice(1).forEach((announcement, index) => {
    demo.advance()
    demo.assertStage(index + 2, announcement)
    assert.equal(demo.ownerDocument.activeElement, demo.outside)
  })
})

test('ignores hidden controls while playback is active', () => {
  const demo = fixture()
  demo.cards[0].click()
  demo.cards[1].dispatchEvent(new Event('click'))
  demo.reset.dispatchEvent(new Event('click'))
  demo.assertStage(1, 'Ready')
  demo.assertExample(demo.cards[0])
  assert.equal(demo.timers.size, 1)
})
