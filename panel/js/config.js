// Public values only (the anon key is safe to publish; RLS protects the data).
// Replace the placeholders before deploying. For local testing, create the git-ignored
// panel/js/config.local.js containing:
//   window.__MONITOR_CONFIG__ = { SUPABASE_URL: 'http://127.0.0.1:54321', SUPABASE_ANON_KEY: '<anon key>' };
const local = window.__MONITOR_CONFIG__ || {};
export const SUPABASE_URL = local.SUPABASE_URL || 'https://YOUR-PROJECT.supabase.co';
export const SUPABASE_ANON_KEY = local.SUPABASE_ANON_KEY || 'YOUR-ANON-KEY';
