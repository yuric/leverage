import assert from 'node:assert/strict'
import { readdirSync, readFileSync } from 'node:fs'
import test from 'node:test'
import { runInNewContext } from 'node:vm'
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

test('the marketing page provides a beta request form with an accessible result', () => {
  const form = block(/<form data-beta-request[^>]*>[\s\S]*?<\/form>/)
  assert.match(form, /method="post"/)
  assert.match(form, /name="email" type="email"[^>]*required/)
  assert.match(form, /name="message"[^>]*maxlength="1500"/)
  assert.match(form, /role="status"[^>]*data-beta-request-status/)
  assert.match(page, /<script type="module" src="\.\/beta-request\.mjs">/)
})

test('beta requests retry unchanged details and confirm both owner channels before clearing', async () => {
  const button = { disabled: false }
  const status = { textContent: '' }
  const fields = new Map([['email', 'owner-audit@example.com'], ['message', 'First message'], ['website', '']])
  const requests = []
  let submit
  let reset = false
  let nextId = 0
  const form = {
    hidden: true,
    querySelector: (selector) => selector.startsWith('button') ? button : status,
    addEventListener: (_event, listener) => { submit = listener },
    reset: () => { reset = true },
  }
  runInNewContext(marketingPage('beta-request.mjs'), {
    document: { querySelector: () => form },
    crypto: { randomUUID: () => String(++nextId) },
    FormData: function () { return fields },
    AbortController,
    setTimeout,
    clearTimeout,
    fetch: async (_url, options) => {
      requests.push(JSON.parse(options.body))
      const email = requests.length === 3 ? 'accepted' : 'failed'
      return { ok: true, json: async () => ({ sent: true, channels: { sms: 'duplicate', email } }) }
    },
  })

  assert.equal(form.hidden, false)
  const event = { preventDefault() {} }
  await submit(event)
  assert.match(status.textContent, /could not be sent/)
  assert.equal(reset, false)
  await submit(event)
  assert.deepEqual(requests[0], requests[1])
  fields.set('message', 'Revised message')
  await submit(event)
  assert.equal(requests[2].event_id, '2')
  assert.equal(requests[2].message, 'Revised message')
  assert.equal(status.textContent, 'Your request was sent.')
  assert.equal(reset, true)
  assert.equal(button.disabled, false)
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
// is "[... to be filled by the owner]". The only two allowed are the
// effective date on terms.html and privacy.html, which the owner sets before
// merge. The allowance is by exact text and exact file, so any other
// placeholder, or that one on another page, still fails.
const publishedPages = readdirSync(new URL('../marketing-page/', import.meta.url)).filter((name) => name.endsWith('.html'))
const allowedPlaceholders = new Map([
  ['terms.html', ['[Effective date — to be filled by the owner]']],
  ['privacy.html', ['[Effective date — to be filled by the owner]']],
])

for (const filename of publishedPages) {
  test(`${filename} shows no owner placeholder except the allowed effective date`, () => {
    const visible = marketingPage(filename).replace(/<!--[\s\S]*?-->/g, '')
    const found = visible.match(/\[[^\]]*to be filled by the owner[^\]]*\]/gi) ?? []
    const allowed = allowedPlaceholders.get(filename) ?? []
    assert.deepEqual(found.filter((text) => !allowed.includes(text)), [])
  })
}

for (const filename of ['terms.html', 'privacy.html']) {
  test(`${filename} keeps the effective date placeholder and the approval banner`, () => {
    const visible = marketingPage(filename).replace(/<!--[\s\S]*?-->/g, '')
    assert.match(visible, /\[Effective date — to be filled by the owner\]/)
    assert.match(visible, /Beta draft awaiting legal approval\./)
  })
}

for (const [filename, heading] of [['privacy.html', /Privacy/], ['terms.html', /Terms/]]) {
  test(`${filename} is a standalone page with the shared Help stylesheet`, () => {
    const source = marketingPage(filename)
    assert.match(source, /<link\b[^>]*\bhref="(?:\.\/)?help\.css"/)
    assert.match(block(/<h1\b[^>]*>[\s\S]*?<\/h1>/, source), heading)
  })
}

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
