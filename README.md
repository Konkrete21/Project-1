# HandyHub

Home-services marketplace for Kenya: customers post jobs, pros make offers, agents post for customers and earn a share of the service fee. Payment is by M-Pesa or cash.

## Files

```
HandyHub.html         the whole website and web app (one file)
supabase/schema.sql   database: tables, security rules and app actions
```

## 1. Try it in demo mode (no setup)

Open `HandyHub.html` in a browser. With no Supabase keys it runs in demo mode: example accounts, data saved only in that browser.

- Customer / pro / agent: go to **Sign in** and tap a demo account button.
- Admin console: footer link **Staff login**, then `admin@demo.ke` / `admin1234`.

## 2. Put it online (GitHub Pages)

1. In this repository on GitHub: **Settings > Pages**.
2. Under **Build and deployment**, Source = **Deploy from a branch**, Branch = **main**, folder **/ (root)**, then **Save**.
3. After a minute or two the site is live at:
   `https://konkrete21.github.io/Project-1/HandyHub.html`

## 3. Connect the real database (Supabase)

1. Create a project at https://supabase.com/dashboard.
2. **SQL Editor > New query**: paste all of `supabase/schema.sql`, click **Run**.
3. **Authentication > URL Configuration**: set **Site URL** to your live page address
   (`https://konkrete21.github.io/Project-1/HandyHub.html`) so email confirmation links come back to the site.
4. Click **Connect** (or **Settings > API Keys**) and copy the **Project URL** and the **publishable / anon** key.
5. In `HandyHub.html`, find `HANDYHUB_CONFIG` and fill in:
   ```js
   const HANDYHUB_CONFIG = {
     supabaseUrl: 'https://YOUR-PROJECT.supabase.co',
     supabaseAnonKey: 'sb_publishable_...'
   };
   ```
   Commit the change. Never put the secret / service_role key here: the page is public.
6. Sign up on the live site with your own email and confirm it.
7. Make yourself admin: in the SQL Editor run the last statement in `schema.sql` (section 9) with your email.
8. Sign in through **Staff login** to reach the admin console.

## Changing prices

Edit the rows in the `agent_commission_tiers` table (Supabase **Table Editor**). The app reads them on load.
The pricing table and calculator on the marketing page are separate and must be edited in `HandyHub.html`.

## Still to build

- `mpesa-stk` Supabase Edge Function (Daraja STK push + callback). The database side is ready: the `mpesa_requests` table and `complete_mpesa_payment()` function. Until then, use cash payment.
