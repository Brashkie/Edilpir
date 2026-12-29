!> Polinomios con los que se calculan a la vez el seno y el coseno en el remolino de las
!> partículas: los de menor error máximo, buscados con el método de Remez.
!>
!> Con f, lo que falta para la vuelta más cercana (de -1/2 a 1/2), se aproximan
!>
!>   s = raíz(2) sen(pi f)   y   c = raíz(2) cos(pi f)
!>
!> y de ahí salen sin más divisiones ni casos sen(2 pi f) = s c y cos(2 pi f) = 1 - s².
!>
!> Escribe `crates/kernels/native/waves.zig`:
!>
!>   gfortran -O2 -static tools/ondas.f90 -o ondas
!>   ondas > crates/kernels/native/waves.zig
program ondas
   implicit none
   integer, parameter :: dp = kind(1.d0), GRADO = 3, NUDOS = GRADO + 2, REJA = 20000
   real(dp), parameter :: PI = acos(-1.0_dp), TOPE = 0.25_dp
   real(dp) :: seno(0:GRADO), coseno(0:GRADO), error_seno, error_coseno

   call remez(.true., seno, error_seno)
   call remez(.false., coseno, error_coseno)
   print '(a)', '//! Polinomios para el seno y el coseno del remolino de las partículas. Los escribe'
   print '(a)', '//! `tools/ondas.f90`; no se editan a mano.'
   print '(a)', '//!'
   print '(a)', '//! Con f de -1/2 a 1/2 y z = f², s = f·sine(z) y c = cosine(z), y de ahí el seno de una'
   print '(a)', '//! vuelta f es s·c y su coseno, 1 - s². Del grado mayor al menor.'
   print '(a)', ''
   print '(a, es7.1)', '/// Error mayor: ', error_seno
   print '(a, 3(es16.9, ", "), es16.9, a)', 'pub const sine = [4]f32{ ', seno(GRADO:0:-1), ' };'
   print '(a, es7.1)', '/// Error mayor: ', error_coseno
   print '(a, 3(es16.9, ", "), es16.9, a)', 'pub const cosine = [4]f32{ ', coseno(GRADO:0:-1), ' };'

contains

   !> Lo que se aproxima, como función de z, y cuánto pesa su error.
   elemental real(dp) function meta(es_seno, z)
      logical, intent(in) :: es_seno
      real(dp), intent(in) :: z
      real(dp) :: f
      f = sqrt(z)
      if (.not. es_seno) then
         meta = sqrt(2.0_dp)*cos(PI*f)
      else if (f < 1e-9_dp) then
         meta = sqrt(2.0_dp)*PI
      else
         meta = sqrt(2.0_dp)*sin(PI*f)/f
      end if
   end function

   elemental real(dp) function peso(es_seno, z)
      logical, intent(in) :: es_seno
      real(dp), intent(in) :: z
      peso = merge(max(sqrt(z), 1e-3_dp), 1.0_dp, es_seno)
   end function

   elemental real(dp) function falta(es_seno, z, c0, c1, c2, c3)
      logical, intent(in) :: es_seno
      real(dp), intent(in) :: z, c0, c1, c2, c3
      falta = (c0 + z*(c1 + z*(c2 + z*c3)) - meta(es_seno, z))*peso(es_seno, z)
   end function

   !> Iguala el error en `NUDOS` puntos con signo alterno, y los lleva a donde es mayor,
   !> hasta que no se mueven.
   subroutine remez(es_seno, c, mayor)
      logical, intent(in) :: es_seno
      real(dp), intent(out) :: c(0:GRADO), mayor
      real(dp) :: x(NUDOS), a(NUDOS, NUDOS + 1), z(0:REJA), e(0:REJA)
      integer :: i, k, vuelta, desde, cuantos

      z = [(TOPE*i/REJA, i=0, REJA)]
      x = [(TOPE/2*(1 - cos(PI*(i - 1)/(NUDOS - 1))), i=1, NUDOS)]
      do vuelta = 1, 30
         do k = 0, GRADO
            a(:, k + 1) = x**k
         end do
         a(:, NUDOS) = [((-1)**i/peso(es_seno, x(i)), i=1, NUDOS)]
         a(:, NUDOS + 1) = meta(es_seno, x)
         call resolver(a)
         c = a(1:GRADO + 1, NUDOS + 1)
         e = falta(es_seno, z, c(0), c(1), c(2), c(3))
         desde = 0
         cuantos = 0
         do i = 1, REJA + 1
            if (i <= REJA) then
               if (e(i)*e(desde) >= 0) cycle
            end if
            cuantos = cuantos + 1
            if (cuantos <= NUDOS) x(cuantos) = z(desde - 1 + maxloc(abs(e(desde:i - 1)), 1))
            desde = min(i, REJA)
         end do
         if (cuantos < NUDOS) stop 'faltan cambios de signo'
      end do
      mayor = maxval(abs(e))
   end subroutine

   !> Gauss con pivote; la última columna acaba siendo la solución.
   subroutine resolver(a)
      real(dp), intent(inout) :: a(:, :)
      real(dp) :: fila(size(a, 2))
      integer :: i, r, p
      do i = 1, size(a, 1)
         p = i - 1 + maxloc(abs(a(i:, i)), 1)
         fila = a(p, :)
         a(p, :) = a(i, :)
         a(i, :) = fila/fila(i)
         do r = 1, size(a, 1)
            if (r /= i) a(r, :) = a(r, :) - a(r, i)*a(i, :)
         end do
      end do
   end subroutine
end program
