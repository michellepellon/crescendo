// ABOUTME: Entry module: fonts, tokens, global styles, then the router.
// ABOUTME: Fonts are bundled rather than fetched from a CDN, so no third party sees traffic.

import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import { BrowserRouter } from 'react-router-dom'

// Only the weights the token scale actually names: 400, 600, 700 for the UI
// face and 400, 600 for data. Shipping the rest would cost bytes nothing renders.
import '@fontsource/atkinson-hyperlegible-next/400.css'
import '@fontsource/atkinson-hyperlegible-next/600.css'
import '@fontsource/atkinson-hyperlegible-next/700.css'
import '@fontsource/ibm-plex-mono/400.css'
import '@fontsource/ibm-plex-mono/600.css'

import './styles/tokens.css'
import './styles/base.css'
import { App } from './app/App'

const container = document.getElementById('root')
if (!container) throw new Error('The #root element is missing from index.html')

createRoot(container).render(
  <StrictMode>
    <BrowserRouter>
      <App />
    </BrowserRouter>
  </StrictMode>,
)
