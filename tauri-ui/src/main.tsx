import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import './index.css'
import App from './App.tsx'

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <App />
  </StrictMode>,
)
requestAnimationFrame(()=>document.getElementById('startup-loader')?.classList.add('hidden'))
setTimeout(()=>document.getElementById('startup-loader')?.remove(),350)
