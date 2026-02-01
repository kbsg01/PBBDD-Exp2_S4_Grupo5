/* ============================================================
   Configuración de sesión (solo presentación en pantalla)
   - Define el formato de salida de fechas como DD/MM/YYYY.
   - Activa la salida de DBMS_OUTPUT para trazabilidad del proceso.
   ============================================================ */
-- Establecer formato de fecha y activar salida de DBMS_OUTPUT
alter session set nls_date_format = 'DD/MM/YYYY';
SET SERVEROUTPUT ON;

/* ============================================================
   CASO 1 - Puntos CIRCULO ALL THE BEST (Año anterior)

   Propósito:
   - Procesar todas las transacciones del año anterior (respecto a la
     fecha de proceso) y calcular puntos por transacción.
   - Guardar resultados en:
     * DETALLE_PUNTOS_TARJETA_CATB  (detalle transaccional)
     * RESUMEN_PUNTOS_TARJETA_CATB  (resumen mensual por tipo)

   Requisitos implementados:
   - Truncado de tablas destino en tiempo de ejecución.
   - Dos cursores:
       1) REF CURSOR sin parámetro (lista de meses del año objetivo).
       2) Cursor explícito con parámetro (transacciones del mes).
   - Cálculo de puntos realizado en PL/SQL (no en SELECT).
   - Uso de VARRAY para parametrizar puntos base y extras.
   ============================================================ */

-- (BIND) Fecha de proceso: permite simular el proceso en cualquier fecha.
-- El año objetivo se obtiene como "año anterior" a esta fecha.
VARIABLE b_fecha_proceso DATE;
EXEC :b_fecha_proceso := SYSDATE;

-- (BIND) Tramos paramétricos para puntos extra (Tabla 1 del enunciado).
-- Estos tramos se evalúan contra el monto total anual del cliente.
VARIABLE b_tramo1_min NUMBER;
VARIABLE b_tramo1_max NUMBER;
VARIABLE b_tramo2_max NUMBER;

EXEC :b_tramo1_min := 500000;
EXEC :b_tramo1_max := 700000;
EXEC :b_tramo2_max := 900000;

SET SERVEROUTPUT ON;

declare
  /* ------------------------------------------------------------
     Variables del proceso (parametrizadas mediante BIND)
     ------------------------------------------------------------ */
   v_fecha_proceso  date   := :b_fecha_proceso;
   v_tramo1_min     number := :b_tramo1_min;
   v_tramo1_max     number := :b_tramo1_max;
   v_tramo2_max     number := :b_tramo2_max;

  /* Año a procesar: siempre corresponde al año anterior al de ejecución */
   v_anio_objetivo  number(4);

  /* ------------------------------------------------------------
     VARRAY de puntos (según requerimiento)
     - Índice 1: puntos base por cada $100.000 (250)
     - Índice 2: extra tramo 1 (300)
     - Índice 3: extra tramo 2 (550)
     - Índice 4: extra tramo 3 (700)
     ------------------------------------------------------------ */
   type t_puntos_varray is
      varray(4) of number;
   v_puntos t_puntos_varray := t_puntos_varray(250, 300, 550, 700);

  /* ------------------------------------------------------------
     Cache del total anual por RUN
     - Optimiza el cálculo del total anual del cliente (se reutiliza).
     - Usa una clave normalizada (v_key_run) para evitar inconsistencias.
     ------------------------------------------------------------ */
   type t_total_anual_map is
      table of number index by varchar2(20);
   v_total_anual_map t_total_anual_map;
   v_key_run         varchar2(20);

  /* ------------------------------------------------------------
     Códigos de tipo de cliente con derecho a puntos extra
     - Se obtienen desde TIPO_CLIENTE para evitar hardcode.
     ------------------------------------------------------------ */
   v_cod_duena      cliente.cod_tipo_cliente%type;
   v_cod_pensionado cliente.cod_tipo_cliente%type;

  /* ------------------------------------------------------------
     REF CURSOR sin parámetro (requerido)
     - Retorna los meses (MMYYYY) que existen en el año objetivo,
       en orden ascendente.
     ------------------------------------------------------------ */
   type t_refcur is ref cursor;
   rc_meses t_refcur;

  /* Mes en procesamiento, en formato MMYYYY */
   v_mes_anno varchar2(6);

  /* ------------------------------------------------------------
     Cursor explícito con parámetro: transacciones del mes
     - Incluye COD_TPTRAN_TARJETA para clasificar por código.
     - Ordenado por fecha, RUN y nro_transaccion según pauta.
     ------------------------------------------------------------ */
   cursor c_trans_mes (p_mes_anno varchar2) is
   select c.numrun                 as numrun,
          c.dvrun                  as dvrun,
          t.nro_tarjeta            as nro_tarjeta,
          tr.nro_transaccion       as nro_transaccion,
          tr.fecha_transaccion     as fecha_transaccion,
          tt.cod_tptran_tarjeta    as cod_tptran_tarjeta,
          tt.nombre_tptran_tarjeta as tipo_transaccion,
          tr.monto_transaccion     as monto_transaccion,
          c.cod_tipo_cliente       as cod_tipo_cliente
     from cliente c
     join tarjeta_cliente t
       on t.numrun = c.numrun
     join transaccion_tarjeta_cliente tr
       on tr.nro_tarjeta = t.nro_tarjeta
     join tipo_transaccion_tarjeta tt
       on tt.cod_tptran_tarjeta = tr.cod_tptran_tarjeta
    where to_char(tr.fecha_transaccion, 'YYYY') = to_char(v_anio_objetivo)
      and to_char(tr.fecha_transaccion, 'MMYYYY') = p_mes_anno
    order by tr.fecha_transaccion, c.numrun, tr.nro_transaccion;

   /* Registro asociado al cursor de transacciones */
   r_trans c_trans_mes%rowtype;

  /* ------------------------------------------------------------
     Acumuladores del resumen mensual
     - Se reinician por cada mes_anno.
     ------------------------------------------------------------ */
   v_monto_total_compras   resumen_puntos_tarjeta_catb.monto_total_compras%type;
   v_puntos_total_compras  resumen_puntos_tarjeta_catb.total_puntos_compras%type;
   v_monto_total_avances   resumen_puntos_tarjeta_catb.monto_total_avances%type;
   v_puntos_total_avances  resumen_puntos_tarjeta_catb.total_puntos_avances%type;
   v_monto_total_savances  resumen_puntos_tarjeta_catb.monto_total_savances%type;
   v_puntos_total_savances resumen_puntos_tarjeta_catb.total_puntos_savances%type;

  /* ------------------------------------------------------------
     Variables auxiliares para cálculo de puntos por transacción
     ------------------------------------------------------------ */
   v_unidades_100k       number;
   v_puntos_base         number;
   v_puntos_extra        number;
   v_puntos_total        number;
   v_total_anual_cliente number;
   v_extra_por_100k      number;

begin
  /* 1) Determinar año objetivo: año anterior a la fecha de proceso */
   v_anio_objetivo := extract(year from v_fecha_proceso) - 1;

  /* 2) Obtener códigos de tipos de cliente que reciben puntos extra
        (Dueña de casa / Pensionados y Tercera Edad) */
   begin
      select tc.cod_tipo_cliente
        into v_cod_duena
        from tipo_cliente tc
       where upper(tc.nombre_tipo_cliente) like '%DUE%CASA%';
   exception
      when no_data_found then
         v_cod_duena := null;
   end;

   begin
      select tc.cod_tipo_cliente
        into v_cod_pensionado
        from tipo_cliente tc
       where upper(tc.nombre_tipo_cliente) like '%PENS%'
          or upper(tc.nombre_tipo_cliente) like '%TERCERA%';
   exception
      when no_data_found then
         v_cod_pensionado := null;
   end;

  /* 3) Preparar ejecución: truncar tablas destino (permite re-ejecución) */
   execute immediate 'TRUNCATE TABLE DETALLE_PUNTOS_TARJETA_CATB';
   execute immediate 'TRUNCATE TABLE RESUMEN_PUNTOS_TARJETA_CATB';

  /* 4) Obtener lista de meses (MMYYYY) presentes en el año objetivo */
   open rc_meses for
     select distinct to_char(tr.fecha_transaccion, 'MMYYYY') as mes_anno
       from transaccion_tarjeta_cliente tr
      where to_char(tr.fecha_transaccion, 'YYYY') = to_char(v_anio_objetivo)
      order by to_char(tr.fecha_transaccion, 'MMYYYY');

   loop
      fetch rc_meses into v_mes_anno;
      exit when rc_meses%notfound;

      /* Reiniciar acumuladores del mes en curso */
      v_monto_total_compras   := 0;
      v_puntos_total_compras  := 0;
      v_monto_total_avances   := 0;
      v_puntos_total_avances  := 0;
      v_monto_total_savances  := 0;
      v_puntos_total_savances := 0;

      /* 5) Procesar transacciones del mes y calcular puntos */
      open c_trans_mes(v_mes_anno);
      loop
         fetch c_trans_mes into r_trans;
         exit when c_trans_mes%notfound;

         /* Normalizar RUN para indexar el cache del total anual */
         v_key_run := trim(to_char(r_trans.numrun));

         /* 5.1 Calcular unidades de $100.000 (monto sin interés) */
         v_unidades_100k := floor(r_trans.monto_transaccion / 100000);

         /* 5.2 Puntos base por transacción */
         v_puntos_base  := v_unidades_100k * v_puntos(1);
         v_puntos_extra := 0;

         /* 5.3 Puntos extra:
                - Solo aplica a dueña de casa / pensionado-tercera edad.
                - El tramo se determina por el total anual del cliente. */
         if (v_cod_duena is not null or v_cod_pensionado is not null)
            and r_trans.cod_tipo_cliente in (nvl(v_cod_duena, -1), nvl(v_cod_pensionado, -2)) then

            /* Obtener total anual del cliente (cacheado) */
            if not v_total_anual_map.exists(v_key_run) then
               select nvl(sum(tr2.monto_transaccion), 0)
                 into v_total_anual_cliente
                 from tarjeta_cliente t2
                 join transaccion_tarjeta_cliente tr2
                   on tr2.nro_tarjeta = t2.nro_tarjeta
                where t2.numrun = r_trans.numrun
                  and to_char(tr2.fecha_transaccion, 'YYYY') = to_char(v_anio_objetivo);

               v_total_anual_map(v_key_run) := v_total_anual_cliente;
            else
               v_total_anual_cliente := v_total_anual_map(v_key_run);
            end if;

            /* Determinar puntos extra por $100.000 según tramo anual */
            if v_total_anual_cliente between v_tramo1_min and v_tramo1_max then
               v_extra_por_100k := v_puntos(2); -- 300
            elsif v_total_anual_cliente between (v_tramo1_max + 1) and v_tramo2_max then
               v_extra_por_100k := v_puntos(3); -- 550
            elsif v_total_anual_cliente > v_tramo2_max then
               v_extra_por_100k := v_puntos(4); -- 700
            else
               v_extra_por_100k := 0;
            end if;

            v_puntos_extra := v_unidades_100k * v_extra_por_100k;
         end if;

         /* Total de puntos de la transacción */
         v_puntos_total := v_puntos_base + v_puntos_extra;

         /* 5.4 Insertar detalle calculado (fecha truncada para quitar hora) */
         insert into detalle_puntos_tarjeta_catb (
            numrun, dvrun, nro_tarjeta, nro_transaccion,
            fecha_transaccion, tipo_transaccion, monto_transaccion, puntos_allthebest
         ) values (
            r_trans.numrun,
            r_trans.dvrun,
            r_trans.nro_tarjeta,
            r_trans.nro_transaccion,
            trunc(r_trans.fecha_transaccion),
            r_trans.tipo_transaccion,
            r_trans.monto_transaccion,
            v_puntos_total
         );

         /* 5.5 Acumular el resumen mensual por código de transacción:
                101 = compras, 102 = avances, 103 = súper avances */
         if r_trans.cod_tptran_tarjeta = 101 then
            v_monto_total_compras  := v_monto_total_compras + r_trans.monto_transaccion;
            v_puntos_total_compras := v_puntos_total_compras + v_puntos_total;
         elsif r_trans.cod_tptran_tarjeta = 102 then
            v_monto_total_avances  := v_monto_total_avances + r_trans.monto_transaccion;
            v_puntos_total_avances := v_puntos_total_avances + v_puntos_total;
         elsif r_trans.cod_tptran_tarjeta = 103 then
            v_monto_total_savances  := v_monto_total_savances + r_trans.monto_transaccion;
            v_puntos_total_savances := v_puntos_total_savances + v_puntos_total;
         end if;

      end loop;
      close c_trans_mes;

      /* 6) Insertar resumen mensual consolidado */
      insert into resumen_puntos_tarjeta_catb (
         mes_anno,
         monto_total_compras,  total_puntos_compras,
         monto_total_avances,  total_puntos_avances,
         monto_total_savances, total_puntos_savances
      ) values (
         v_mes_anno,
         v_monto_total_compras,  v_puntos_total_compras,
         v_monto_total_avances,  v_puntos_total_avances,
         v_monto_total_savances, v_puntos_total_savances
      );

   end loop;

   /* Cierre del cursor de meses */
   close rc_meses;

   /* Confirmación transaccional */
   commit;
   dbms_output.put_line('CASO 1 OK -> Año objetivo: ' || v_anio_objetivo);

exception
   when others then
      /* Reversión completa en caso de error */
      rollback;
      dbms_output.put_line('CASO 1 ERROR: ' || sqlerrm);
      raise;
end;
/


/* ============================================================
    CASO 2 - Aporte SBIF (Avances y Súper Avances) - Mismo año
    - TRUNCA tablas destino en ejecución
    - Dos cursores explícitos (uno con parámetro)
    - Cálculo de aporte en PL/SQL (no en SELECT)
============================================================ */
VARIABLE b_fecha_proceso DATE;
EXEC :b_fecha_proceso := SYSDATE;

declare
   v_fecha_proceso  date := :b_fecha_proceso;
   v_anio_objetivo  number(4);

  /* Cursor explícito sin parámetro: meses del año con Avance/Súper Avance (102,103) */
   cursor c_meses is
   select distinct to_char(
      tr.fecha_transaccion,
      'MMYYYY'
   ) as mes_anno
     from transaccion_tarjeta_cliente tr
     join tipo_transaccion_tarjeta tt
   on tt.cod_tptran_tarjeta = tr.cod_tptran_tarjeta
    where extract(year from tr.fecha_transaccion) = v_anio_objetivo
      and tt.cod_tptran_tarjeta in ( 102,
                                     103 )
    order by to_char(
      tr.fecha_transaccion,
      'MMYYYY'
   );

  /* Cursor explícito con parámetro: transacciones del mes */
   cursor c_trans_mes (
      p_mes_anno varchar2
   ) is
   select c.numrun as numrun,
          c.dvrun as dvrun,
          t.nro_tarjeta as nro_tarjeta,
          tr.nro_transaccion as nro_transaccion,
          tr.fecha_transaccion as fecha_transaccion,
          tt.cod_tptran_tarjeta as cod_tptran_tarjeta,
          tt.nombre_tptran_tarjeta as tipo_transaccion,
          tr.monto_total_transaccion as monto_total_transaccion
     from cliente c
     join tarjeta_cliente t
   on t.numrun = c.numrun
     join transaccion_tarjeta_cliente tr
   on tr.nro_tarjeta = t.nro_tarjeta
     join tipo_transaccion_tarjeta tt
   on tt.cod_tptran_tarjeta = tr.cod_tptran_tarjeta
    where extract(year from tr.fecha_transaccion) = v_anio_objetivo
      and to_char(
      tr.fecha_transaccion,
      'MMYYYY'
   ) = p_mes_anno
      and tt.cod_tptran_tarjeta in ( 102,
                                     103 )
    order by tr.fecha_transaccion,
             c.numrun;

   r_trans          c_trans_mes%rowtype;

  /* Para tramo y aporte */
   v_porc_aporte    tramo_aporte_sbif.porc_aporte_sbif%type;
   v_aporte_sbif    detalle_aporte_sbif.aporte_sbif%type;

  /* Acumuladores por mes y tipo */
   v_monto_avance   number;
   v_aporte_avance  number;
   v_monto_savance  number;
   v_aporte_savance number;
begin
   v_anio_objetivo := extract(year from v_fecha_proceso);
   execute immediate 'TRUNCATE TABLE DETALLE_APORTE_SBIF';
   execute immediate 'TRUNCATE TABLE RESUMEN_APORTE_SBIF';
   for r_mes in c_meses loop
      v_monto_avance := 0;
      v_aporte_avance := 0;
      v_monto_savance := 0;
      v_aporte_savance := 0;
      open c_trans_mes(r_mes.mes_anno);
      loop
         fetch c_trans_mes into r_trans;
         exit when c_trans_mes%notfound;

      /* Obtener % aporte según TRAMO_APORTE_SBIF */
         begin
            select ta.porc_aporte_sbif
              into v_porc_aporte
              from tramo_aporte_sbif ta
             where r_trans.monto_total_transaccion between ta.tramo_inf_av_sav and ta.tramo_sup_av_sav;
         exception
            when no_data_found then
          -- Si algún monto no cae en ningún tramo, abortamos con mensaje claro
               raise_application_error(
                  -20001,
                  'No existe tramo en TRAMO_APORTE_SBIF para monto_total_transaccion=' || r_trans.monto_total_transaccion
               );
         end;

      /* Calcular aporte en PL/SQL */
         v_aporte_sbif := round(
            r_trans.monto_total_transaccion *(v_porc_aporte / 100),
            0
         );

      /* Insertar detalle: TRUNC fecha para dejar solo DD/MM/AAAA (sin hora) */
         insert into detalle_aporte_sbif (
            numrun,
            dvrun,
            nro_tarjeta,
            nro_transaccion,
            fecha_transaccion,
            tipo_transaccion,
            monto_transaccion,
            aporte_sbif
         ) values ( r_trans.numrun,
                    r_trans.dvrun,
                    r_trans.nro_tarjeta,
                    r_trans.nro_transaccion,
                    trunc(r_trans.fecha_transaccion),
                    r_trans.tipo_transaccion,
                    r_trans.monto_total_transaccion,
                    v_aporte_sbif );

      /* Acumular resumen por tipo usando el CÓDIGO */
         if r_trans.cod_tptran_tarjeta = 102 then
            v_monto_avance := v_monto_avance + r_trans.monto_total_transaccion;
            v_aporte_avance := v_aporte_avance + v_aporte_sbif;
         elsif r_trans.cod_tptran_tarjeta = 103 then
            v_monto_savance := v_monto_savance + r_trans.monto_total_transaccion;
            v_aporte_savance := v_aporte_savance + v_aporte_sbif;
         end if;

      end loop;
      close c_trans_mes;
      if v_monto_avance > 0 then
         insert into resumen_aporte_sbif (
            mes_anno,
            tipo_transaccion,
            monto_total_transacciones,
            aporte_total_abif
         ) values ( r_mes.mes_anno,
                    'Avance en Efectivo',
                    v_monto_avance,
                    v_aporte_avance );
      end if;

      if v_monto_savance > 0 then
         insert into resumen_aporte_sbif (
            mes_anno,
            tipo_transaccion,
            monto_total_transacciones,
            aporte_total_abif
         ) values ( r_mes.mes_anno,
                    'Súper Avance en Efectivo',
                    v_monto_savance,
                    v_aporte_savance );
      end if;

   end loop;

   commit;
   dbms_output.put_line('CASO 2 OK -> Año objetivo: ' || v_anio_objetivo);
exception
   when others then
      rollback;
      dbms_output.put_line('CASO 2 ERROR: ' || sqlerrm);
      raise;
end;
/


/* ============================================================
    Consultas de verificación de resultados
============================================================ */

-- Caso 1
-- select *
--   from detalle_puntos_tarjeta_catb;

-- select *
--   from resumen_puntos_tarjeta_catb
--  order by mes_anno;


-- Caso 2
-- select *
--   from detalle_aporte_sbif;

-- select *
--   from resumen_aporte_sbif;