!> Luz que devuelve o deja pasar un cristal esmerilado (GGX, Smith) si solo se cuenta el
!> primer encuentro con sus microfacetas. Lo que falta hasta 1 se pierde, y el render lo
!> repone.
!>
!> Escribe `crates/kernels/native/glass.zig`: una tabla por cociente de índices, con una
!> fila por rugosidad y una columna por ángulo.
!>
!>   gfortran -O3 -fopenmp -static tools/microfacetas.f90 tools/vidrio.f90 -o vidrio
!>   vidrio > crates/kernels/native/glass.zig
program vidrio
   use microfacetas
   implicit none
   integer, parameter :: PASOS = 400, LADO = 16, INDICES = 17
   !> Hasta un índice de 4: (4 - 1)/(4 + 1).
   real(dp), parameter :: EXTREMO = 0.6_dp
   integer :: i, j, k
   real(dp) :: tabla(LADO, LADO, INDICES)

   !$omp parallel do collapse(3) schedule(dynamic)
   do k = 1, INDICES
      do j = 1, LADO
         do i = 1, LADO
            tabla(i, j, k) = conservada(mirar(coseno_de(i, LADO), alfa_de(j, LADO)), cociente(k))
         end do
      end do
   end do

   print '(a)', '//! Parte de la luz que conserva un cristal esmerilado con un solo encuentro entre sus'
   print '(a)', '//! microfacetas. La escribe `tools/vidrio.f90`; no se edita a mano.'
   print '(a)', '//!'
   print '(a)', '//! Por tablas, la raíz con signo de (eta - 1)/(eta + 1), desde -limit hasta limit; por'
   print '(a)', '//! filas, la rugosidad, y por columnas, la raíz del coseno con el que se mira.'
   print '(a)', ''
   print '(a, f3.1, a)', 'pub const limit = ', EXTREMO, ';'
   print '(a)', ''
   print '(a, i0, a, i0, a, i0, a)', 'pub const kept = [', INDICES, '][', LADO, '][', LADO, ']f32{'
   do k = 1, INDICES
      print '(a, f6.4)', '    .{ // eta = ', cociente(k)
      do j = 1, LADO
         print '("        .{ ", 15(f6.4, ", "), f6.4, " },")', tabla(:, j, k)
      end do
      print '(a)', '    },'
   end do
   print '(a)', '};'

contains

   pure function cociente(k) result(eta)
      integer, intent(in) :: k
      real(dp) :: eta, x
      ! Al cuadrado, porque cerca de 1 es donde más cambia.
      x = 2*real(k - 1, dp)/(INDICES - 1) - 1
      x = EXTREMO*x*abs(x)
      eta = (1 + x)/(1 - x)
   end function cociente

   !> Media, sobre las microfacetas visibles, de lo que sale reflejado por arriba más lo
   !> que sale refractado por abajo.
   pure function conservada(m, eta) result(parte)
      type(vista), intent(in) :: m
      real(dp), intent(in) :: eta
      real(dp) :: parte, h(3), c, dentro, refleja, sale
      integer :: a, b
      parte = 0
      do a = 1, PASOS
         do b = 1, PASOS
            h = normal(m, a, b, PASOS)
            c = m%seno*h(1) + m%coseno*h(3)
            refleja = fresnel(c, eta)
            sale = 2*c*h(3) - m%coseno
            if (sale > 0) parte = parte + refleja*(1 + m%sombra)/(1 + m%sombra + lambda(sale, m%alfa))
            if (refleja < 1) then
               dentro = sqrt(max(1 - eta**2*(1 - c**2), 0.0_dp))
               sale = (eta*c - dentro)*h(3) - eta*m%coseno
               if (sale < 0) parte = parte + (1 - refleja)/(1 + lambda(-sale, m%alfa))
            end if
         end do
      end do
      parte = parte/PASOS**2
   end function conservada

   !> Parte que se refleja, con luz sin polarizar.
   pure function fresnel(c, eta) result(parte)
      real(dp), intent(in) :: c, eta
      real(dp) :: parte, seno2, dentro
      seno2 = eta**2*max(1 - c**2, 0.0_dp)
      if (seno2 >= 1) then
         parte = 1
         return
      end if
      dentro = sqrt(1 - seno2)
      parte = (((eta*c - dentro)/(eta*c + dentro))**2 + ((c - eta*dentro)/(c + eta*dentro))**2)/2
   end function fresnel
end program vidrio
