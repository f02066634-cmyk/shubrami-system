-- الهجرة: توسيع قراءة profiles لحاملي صلاحيتَي الإدارة
-- التاريخ: 2026-08-10
-- السبب: إكمال ترابط صلاحيتَي manage_expense_categories و manage_bank_accounts —
--        كان حامل الصلاحية يرى بنوده/حساباته وتخصيصاتها لكن لا يرى أسماء الموظفين
--        المخصّصين لها لأن سياسة profiles SELECT كانت «صفّه أو المدير» فقط.
--        هذا التوسيع يجعله يقرأ أسماء المستخدمين (للعرض والإسناد) تماماً كالمدير.
--
-- الأمان: profiles لا تحوي بيانات حسّاسة (المصادقة في auth.users) — فقط
--         id/username/name/role/allowed_tabs. الموظف بلا صلاحية يبقى معزولاً
--         (صفّه فقط). سياستا UPDATE/DELETE بلا مساس (is_admin فقط) — لا تصعيد.

DROP POLICY "select own or admin" ON public.profiles;

CREATE POLICY "select own or admin" ON public.profiles
  FOR SELECT TO public
  USING ((id = auth.uid()) OR is_admin()
    OR has_permission('manage_expense_categories')
    OR has_permission('manage_bank_accounts'));
