!> Luz que devuelve una superficie metálica rugosa (GGX, Smith) si solo se cuenta el primer
!> rebote entre sus microfacetas. Lo que falta hasta 1 se pierde, y el render lo repone.
!>
!> Escribe la tabla `returned` de `crates/kernels/native/trace.zig`: una fila por rugosidad
!> y una columna por ángulo. Con un argumento, la escribe con otro número de lados.
program metal
   implicit none
   integer, parameter :: dp = kind(1.0d0)
   real(dp), parameter :: PI = acos(-1.0_dp)
   integer, parameter :: PASOS = 600
   integer :: lado, i, j
   real(dp), allocatable :: tabla(:, :)
   character(len=16) :: texto
   lado = 16
   if (command_argument_count() > 0) then
      call get_command_argument(1, texto)
      read (texto, *) lado
   end if
   allocate (tabla(lado, lado))
   !$omp parallel do collapse(2) schedule(dynamic)
   do j = 1, lado
      do i = 1, lado
         ! El coseno va al cuadrado: al ras es donde más cambia.
         tabla(i, j) = devuelta(max((real(i - 1, dp)/(lado - 1))**2, 1e-4_dp), max(real(j - 1, dp)/(lado - 1), 0.02_dp)**2)
      end do
   end do
   do j = 1, lado
      write (texto, '(i0)') lado - 1
      print '("    .{ ", '//trim(texto)//'(f6.4, ", "), f6.4, " },")', tabla(:, j)
   end do

contains

   !> Media de lo que se ve de cada microfaceta visible (Heitz, 2018), por el punto medio
   !> en el disco del que salen.
   pure function devuelta(coseno, alfa) result(parte)
      real(dp), intent(in) :: coseno, alfa
      real(dp) :: parte, seno, v(3), t2(3), h(3), l(3), r, giro, x, y, mezcla, sombra
      integer :: a, b
      seno = sqrt(max(1 - coseno**2, 0.0_dp))
      v = [alfa*seno, 0.0_dp, coseno]
      v = v/norm2(v)
      ! El primer eje del disco es [0, 1, 0], y el otro, perpendicular a los dos.
      t2 = [-v(3), 0.0_dp, v(1)]
      mezcla = (1 + v(3))/2
      sombra = lambda(coseno, alfa)
      parte = 0
      do a = 1, PASOS
         r = sqrt((a - 0.5_dp)/PASOS)
         do b = 1, PASOS
            giro = 2*PI*(b - 0.5_dp)/PASOS
            x = r*cos(giro)
            y = (1 - mezcla)*sqrt(max(1 - x**2, 0.0_dp)) + mezcla*r*sin(giro)
            h = x*[0.0_dp, 1.0_dp, 0.0_dp] + y*t2 + sqrt(max(1 - x**2 - y**2, 0.0_dp))*v
            h = [alfa*h(1), alfa*h(2), max(h(3), 0.0_dp)]
            h = h/norm2(h)
            l = 2*(seno*h(1) + coseno*h(3))*h - [seno, 0.0_dp, coseno]
            if (l(3) > 0) parte = parte + (1 + sombra)/(1 + sombra + lambda(l(3), alfa))
         end do
      end do
      parte = parte/PASOS**2
   end function devuelta

   pure function lambda(coseno, alfa) result(valor)
      real(dp), intent(in) :: coseno, alfa
      real(dp) :: valor
      valor = (sqrt(1 + alfa**2*max(1 - coseno**2, 0.0_dp)/max(coseno**2, 1e-12_dp)) - 1)/2
   end function lambda
end program metal
