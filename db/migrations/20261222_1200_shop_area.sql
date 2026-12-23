-- الهجرة: المساحة الحقيقية للمحل (area) عبر دورة حياة العقد
-- التاريخ: 2026-12-22
-- السبب: المساحة لم تكن تُدخَل من الواجهة، و rpc_renew_contract يثبّتها على 60
--        (فتُفقَد القيمة الحقيقية عند التجديد). هذا التعديل:
--         (1) rpc_new_contract يستقبل مساحة كل محل (p_areas) ويحفظها.
--         (2) rpc_renew_contract يحمل مساحة المحل الحقيقية بدل الرقم الثابت 60.
--         (3) rpc_vacate_contract يحمل المساحة الحقيقية للصف الشاغر البديل بدل coalesce(area,60).
-- ملاحظة بنية: shops.area = numeric NULL بلا DEFAULT — لا حاجة لأي ALTER على الجدول.

CREATE OR REPLACE FUNCTION public.rpc_new_contract(p_shop_ids text[], p_tenant text, p_ejar_number text, p_start_date text, p_end_date text, p_annual_rent numeric, p_areas numeric[] DEFAULT NULL::numeric[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
declare
  v_shop_id      text;
  v_shop         public.shops%rowtype;
  v_conflict     public.shops%rowtype;
  v_row          jsonb;
  v_updated      jsonb := '[]'::jsonb;
  v_idx          int := 0;
  v_is_main      boolean;
  v_entity_id    uuid := gen_random_uuid();
  v_shop_numbers text[] := '{}';
  v_group_count  int;
begin
  if p_shop_ids is null or array_length(p_shop_ids, 1) is null then
    raise exception 'لا توجد محلات لمعالجتها';
  end if;

  v_group_count := array_length(p_shop_ids, 1);

  foreach v_shop_id in array p_shop_ids loop
    select * into v_shop from public.shops where id = v_shop_id for update;

    if not found then
      raise exception 'المحل بالمعرّف % غير موجود', v_shop_id;
    end if;

    if v_shop.status <> 'شاغر' then
      raise exception '% ضمن كيان نشط أو غير شاغر (الحالة الحالية: %) — لا يمكن التعاقد عليه',
        v_shop."shopNumber", v_shop.status;
    end if;

    select * into v_conflict
      from public.shops
      where "shopNumber" = v_shop."shopNumber"
        and status like 'أرشيف%'
        and "startDate" is not null and "startDate" <> '-'
        and coalesce(actual_end_date, "endDate") <> '-'
        and p_start_date < coalesce(actual_end_date, "endDate")
        and p_end_date   > "startDate"
      order by "startDate" desc
      limit 1;

    if found then
      raise exception 'تعارض تواريخ: % كان مؤجراً للمستأجر "%" خلال الفترة (% إلى %) — لا يمكن أن يبدأ العقد الجديد قبل %',
        v_shop."shopNumber", v_conflict.tenant, v_conflict."startDate",
        coalesce(v_conflict.actual_end_date, v_conflict."endDate"),
        (coalesce(v_conflict.actual_end_date, v_conflict."endDate")::date + 1)::text;
    end if;

    v_shop_numbers := array_append(v_shop_numbers, v_shop."shopNumber");
  end loop;

  v_idx := 0;
  foreach v_shop_id in array p_shop_ids loop
    v_is_main := (v_idx = 0);

    update public.shops
       set status         = case when v_is_main then 'مؤجر' else 'مدمج' end,
           tenant          = p_tenant,
           "ejarNumber"    = p_ejar_number,
           "annualRent"    = case when v_is_main then p_annual_rent else 0 end,
           "startDate"     = p_start_date,
           "endDate"       = p_end_date,
           collected       = 0,
           area            = coalesce(p_areas[v_idx + 1], area),  -- ← جديد: المساحة الحقيقية (أو الإبقاء على القائمة إن لم تُمرَّر)
           "isGroupMain"   = case when v_group_count > 1 then v_is_main else false end,
           "groupShops"    = case when v_group_count > 1 then to_jsonb(v_shop_numbers) else null end,
           entity_id       = v_entity_id,
           last_entity_id  = null
     where id = v_shop_id
    returning to_jsonb(shops.*) into v_row;

    v_updated := v_updated || jsonb_build_array(v_row);
    v_idx := v_idx + 1;
  end loop;

  return jsonb_build_object(
    'entity_id',     v_entity_id,
    'updated_shops', v_updated
  );
end;
$function$;

-- ---------------------------------------------------------------------------
-- rpc_renew_contract(...) — تجديد عقد كيان (مع مسار تجاوز إداري للدين المتبقي)

-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.rpc_renew_contract(p_shop_ids text[], p_tenant text, p_ejar_number text, p_start_date text, p_end_date text, p_annual_rent numeric, p_admin_override boolean DEFAULT false, p_entity_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
declare
  v_shop_id      text;
  v_shop         public.shops%rowtype;
  v_row          jsonb;
  v_debts        jsonb := '[]'::jsonb;   -- ← جديد (يُعبأ فقط في مسار التجاوز)
  v_archived     jsonb := '[]'::jsonb;
  v_new_shops    jsonb := '[]'::jsonb;
  v_remaining    numeric;
  v_new_id       text;
  v_idx          int := 0;
  v_is_main      boolean;
  v_shop_numbers text[] := '{}';
  v_group_count  int;
begin
  if p_shop_ids is null or array_length(p_shop_ids, 1) is null then
    raise exception 'لا توجد محلات لمعالجتها';
  end if;

  if p_entity_id is null then
    raise exception 'p_entity_id مطلوب - لا يمكن التجديد بدون تحديد هوية الكيان المستمر';
  end if;

  v_group_count := array_length(p_shop_ids, 1);

  -- التحقق من صلاحية المدير مرة واحدة قبل الحلقة (إن طُلب التجاوز)
  if p_admin_override then
    if not has_permission('renew_override') then
      raise exception 'غير مصرح: التجديد الاستثنائي يتطلب صلاحية renew_override.';
    end if;
  end if;

  -- المرحلة 1: قفل الصفوف + التحقق من الحالة + تطابق entity_id + معالجة الدين
  foreach v_shop_id in array p_shop_ids loop
    select * into v_shop from public.shops where id = v_shop_id for update;

    if not found then
      raise exception 'المحل بالمعرّف % غير موجود', v_shop_id;
    end if;

    if v_shop.status not in ('أرشيف - منتهي', 'مؤجر', 'مدمج') then
      raise exception 'المحل % ليس في حالة قابلة للتجديد (الحالة الحالية: %)',
        v_shop."shopNumber", v_shop.status;
    end if;

    if v_shop.entity_id is distinct from p_entity_id then
      raise exception 'تعارض: المحل % لا ينتمي لنفس الكيان الممرَّر (entity_id غير متطابق)',
        v_shop."shopNumber";
    end if;

    v_remaining := greatest(0, coalesce(v_shop."annualRent", 0) - coalesce(v_shop.collected, 0));

    if v_remaining > 0 then
      if not p_admin_override then
        -- المسار العادي: رفض التجديد مع وجود دين
        raise exception 'لا يمكن التجديد - يوجد دين متبقٍّ قدره % ريال على المحل %. يجب سداد الدين بالكامل قبل التجديد.',
          v_remaining, v_shop."shopNumber";
      end if;

      -- مسار التجاوز الاستثنائي: إدراج الدين ثم متابعة التجديد
      v_new_id := 'D-' || floor(extract(epoch from clock_timestamp()) * 1000)::bigint::text
                       || '-' || v_shop."shopNumber";
      insert into public.debts (id, year, tenant, details, amount, original_amount, entity_id)
      values (
        v_new_id,
        to_char(current_date, 'YYYY-MM-DD'),
        v_shop.tenant,
        'دين متبقٍ من تجديد استثنائي (بموافقة المدير) - المحل ' || v_shop."shopNumber"
          || ' (عقد سابق رقم ' || v_shop."ejarNumber" || ')',
        v_remaining,
        v_remaining,
        p_entity_id
      )
      returning to_jsonb(debts.*) into v_row;
      v_debts := v_debts || jsonb_build_array(v_row);
    end if;

    v_shop_numbers := array_append(v_shop_numbers, v_shop."shopNumber");
  end loop;

  -- المرحلة 2: أرشفة الصف القديم (مع تسجيل actual_end_date) + إنشاء الصف الجديد
  v_idx := 0;
  foreach v_shop_id in array p_shop_ids loop
    select * into v_shop from public.shops where id = v_shop_id;
    v_is_main := (v_idx = 0);

    update public.shops
       set status = 'أرشيف - مجدد',
           actual_end_date = "endDate"
     where id = v_shop_id
    returning to_jsonb(shops.*) into v_row;
    v_archived := v_archived || jsonb_build_array(v_row);

    v_new_id := 'row-' || floor(extract(epoch from clock_timestamp()) * 1000)::bigint::text
                       || '-' || v_shop."shopNumber";

    insert into public.shops (
      id, "shopNumber", area, status, tenant, "ejarNumber",
      "annualRent", "startDate", "endDate", collected, "isGroupMain", "groupShops",
      entity_id, last_entity_id
    )
    values (
      v_new_id,
      v_shop."shopNumber",
      v_shop.area,  -- ← حمل المساحة الحقيقية للمحل بدل الرقم الثابت 60
      case when v_is_main then 'مؤجر' else 'مدمج' end,
      p_tenant,
      p_ejar_number,
      case when v_is_main then p_annual_rent else 0 end,
      p_start_date,
      p_end_date,
      0,
      case when v_group_count > 1 then v_is_main else false end,
      case when v_group_count > 1 then to_jsonb(v_shop_numbers) else null end,
      p_entity_id,
      null
    )
    returning to_jsonb(shops.*) into v_row;
    v_new_shops := v_new_shops || jsonb_build_array(v_row);

    v_idx := v_idx + 1;
  end loop;

  return jsonb_build_object(
    'debts',          v_debts,        -- ← مضاف (فارغ [] في المسار العادي، مُعبأ في التجاوز)
    'archived_shops', v_archived,
    'new_shops',      v_new_shops
  );
end;
$function$;

-- ---------------------------------------------------------------------------
-- rpc_vacate_contract(...) — إخلاء عقد كيان (مع إنشاء دين المتبقي واستثناء المدير)

-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.rpc_vacate_contract(p_shop_ids text[], p_installment_ids text[], p_hard_delete boolean, p_actual_end_date text DEFAULT NULL::text, p_debt_override_amount numeric DEFAULT NULL::numeric, p_archive_status text DEFAULT 'أرشيف - مخلى'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
declare
  v_shop_id       text;
  v_inst_id       text;
  v_shop          public.shops%rowtype;
  v_row           jsonb;
  v_debts         jsonb := '[]'::jsonb;
  v_archived      jsonb := '[]'::jsonb;
  v_vacant        jsonb := '[]'::jsonb;
  v_deleted_ids   jsonb := '[]'::jsonb;
  v_cancelled     jsonb := '[]'::jsonb;
  v_remaining     numeric;
  v_debt_amount   numeric;
  v_new_id        text;
  v_cancelled_at  timestamptz := now();
begin
  if p_shop_ids is null or array_length(p_shop_ids, 1) is null then
    raise exception 'لا توجد محلات لمعالجتها';
  end if;

  -- وسم الأرشفة: إخلاء أو منتهٍ فقط
  if p_archive_status not in ('أرشيف - مخلى', 'أرشيف - منتهي') then
    raise exception 'وسم الأرشفة غير صالح (%).', p_archive_status;
  end if;

  -- سدّ الثغرة: أرشفة العقد كمنتهٍ تتطلب صلاحية archive_expired
  -- (الإخلاء العادي 'أرشيف - مخلى' يبقى مفروضاً بصلاحية التبويب shops update).
  if p_archive_status = 'أرشيف - منتهي' and not has_permission('archive_expired') then
    raise exception 'أرشفة العقد كمنتهٍ تتطلب صلاحية archive_expired.';
  end if;

  foreach v_shop_id in array p_shop_ids loop
    select * into v_shop from public.shops where id = v_shop_id for update;

    if not found then
      raise exception 'المحل بالمعرّف % غير موجود', v_shop_id;
    end if;

    if v_shop.status not in ('مؤجر', 'مدمج', 'أرشيف - منتهي') then
      raise exception 'المحل % ليس في حالة قابلة للإخلاء (الحالة الحالية: %)',
        v_shop."shopNumber", v_shop.status;
    end if;

    if p_actual_end_date is not null and (p_actual_end_date < v_shop."startDate" or p_actual_end_date > v_shop."endDate") then
      raise exception 'تاريخ المغادرة الفعلي (%) يجب أن يقع بين تاريخ بداية العقد (%) ونهايته (%) للمحل %',
        p_actual_end_date, v_shop."startDate", v_shop."endDate", v_shop."shopNumber";
    end if;

    v_remaining := greatest(0, coalesce(v_shop."annualRent", 0) - coalesce(v_shop.collected, 0));

    if v_remaining > 0 then
      if p_debt_override_amount is not null then
        if not has_permission('vacate_override') then
          raise exception 'غير مصرح: الإخلاء المبكر بدين مخفّض يتطلب صلاحية vacate_override.';
        end if;
        if p_debt_override_amount < 0 or p_debt_override_amount > v_remaining then
          raise exception 'قيمة الدين المعتمدة (%) يجب أن تكون بين 0 والمتبقي الفعلي (%) للمحل %',
            p_debt_override_amount, v_remaining, v_shop."shopNumber";
        end if;
        v_debt_amount := p_debt_override_amount;
      else
        v_debt_amount := v_remaining;
      end if;

      if v_debt_amount > 0 then
        v_new_id := 'D-' || floor(extract(epoch from clock_timestamp()) * 1000)::bigint::text
                         || '-' || v_shop."shopNumber";
        insert into public.debts (id, year, tenant, details, amount, original_amount, entity_id)
        values (
          v_new_id,
          to_char(current_date, 'YYYY-MM-DD'),
          v_shop.tenant,
          case when p_debt_override_amount is not null and p_debt_override_amount < v_remaining then
            'دين متبقٍ من مغادرة مبكرة (استثناء إداري) - المحل ' || v_shop."shopNumber"
              || ' — اعتماد مبلغ مخفّض (' || v_debt_amount || ' ريال) من أصل متبقٍ فعلي (' || v_remaining || ' ريال)'
          else
            'دين متبقٍ من مغادرة المستأجر - المحل ' || v_shop."shopNumber"
              || ' (عقد سابق رقم ' || v_shop."ejarNumber" || ')'
          end,
          v_debt_amount,
          v_debt_amount,
          v_shop.entity_id
        )
        returning to_jsonb(debts.*) into v_row;
        v_debts := v_debts || jsonb_build_array(v_row);
      end if;
    end if;

    update public.shops
       set status = p_archive_status,
           actual_end_date = coalesce(p_actual_end_date, "endDate")
     where id = v_shop_id
    returning to_jsonb(shops.*) into v_row;
    v_archived := v_archived || jsonb_build_array(v_row);

    v_new_id := 'row-' || floor(extract(epoch from clock_timestamp()) * 1000)::bigint::text
                       || '-' || v_shop."shopNumber";
    insert into public.shops (
      id, "shopNumber", area, status, tenant, "ejarNumber",
      "annualRent", "startDate", "endDate", collected, "isGroupMain", "groupShops",
      entity_id, last_entity_id
    )
    values (
      v_new_id,
      v_shop."shopNumber",
      v_shop.area,  -- ← حمل المساحة الحقيقية (لا تلفيق 60 عند NULL)
      'شاغر',
      '-', '-',
      coalesce(v_shop."annualRent", 15000),
      '-', '-',
      0, false, null,
      null, v_shop.entity_id
    )
    returning to_jsonb(shops.*) into v_row;
    v_vacant := v_vacant || jsonb_build_array(v_row);
  end loop;

  if p_installment_ids is not null and array_length(p_installment_ids, 1) > 0 then
    if p_hard_delete then
      foreach v_inst_id in array p_installment_ids loop
        delete from public.installments where id = v_inst_id;
        if found then
          v_deleted_ids := v_deleted_ids || to_jsonb(v_inst_id);
        end if;
      end loop;
    else
      foreach v_inst_id in array p_installment_ids loop
        update public.installments
           set status = 'ملغى',
               cancel_reason = 'مغادرة المستأجر',
               cancelled_at = v_cancelled_at
         where id = v_inst_id
        returning to_jsonb(installments.*) into v_row;
        if found then
          v_cancelled := v_cancelled || jsonb_build_array(v_row);
        end if;
      end loop;
    end if;
  end if;

  return jsonb_build_object(
    'debts',                    v_debts,
    'archived_shops',           v_archived,
    'vacant_shops',             v_vacant,
    'deleted_installment_ids',  v_deleted_ids,
    'cancelled_installments',   v_cancelled
  );
end;
$function$;
