// Public values only (the anon key is safe to publish; RLS protects the data).
// Replace the placeholders before deploying. For local testing, create the git-ignored
// panel/js/config.local.js containing:
//   window.__MONITOR_CONFIG__ = { SUPABASE_URL: 'http://127.0.0.1:54321', SUPABASE_ANON_KEY: '<anon key>' };
const local = window.__MONITOR_CONFIG__ || {};
export const SUPABASE_URL = local.SUPABASE_URL || 'https://szwftczsxchifrkkymnc.supabase.co';
export const SUPABASE_ANON_KEY = local.SUPABASE_ANON_KEY || 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InN6d2Z0Y3pzeGNoaWZya2t5bW5jIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTY4MTk4MzksImV4cCI6MjExMjM5NTgzOX0.YcoK5V7UNA7aB1YWxd1y7P1SQq3mxz3D-kZhdoif23c';
